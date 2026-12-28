import Foundation
import Logging
import Network
import Synchronization

// MARK: - Receive Loop

/// Inbound half of `RedisClient`: the NWConnection receive loop, RESP stream
/// dispatch to pending completions, and cancellation bookkeeping.
nonisolated extension RedisClient {
    private func removePendingCompletion(_ completion: PendingCommand) {
        removePendingCompletion(id: completion.id)
    }

    private func removePendingCompletion(id: UUID) {
        state.withLock { state in
            state.removeResponse(id: id)
        }
    }

    private func cancelPendingResponseSlot(id: UUID) {
        state.withLock { state in
            state.cancelResponseSlot(id: id)
        }
    }

    func failPendingCompletion(_ completion: PendingCommand, with error: any Error) {
        removePendingCompletion(completion)
        completion.complete(.failure(error))
    }

    /// Cancels inline on the caller: `PendingCommand` and the pending queue
    /// are `Mutex`-guarded, so both orderings relative to the queue-side
    /// enqueue are safe. If the enqueue block has not run yet, `cancel()`
    /// marks the command completed and the block sees `isCompleted` and bails;
    /// if it has, the queued slot is replaced with `.cancelled`. Running
    /// directly keeps cancellation prompt instead of waiting behind queued
    /// connection work.
    func cancelPendingCompletion(_ completion: PendingCommand) {
        let shouldRemoveFromQueue = completion.cancel()
        if shouldRemoveFromQueue {
            removePendingCompletion(completion)
        } else {
            cancelPendingResponseSlot(id: completion.id)
        }
    }

    func cancelPendingCompletions(_ batch: PendingCommandBatch) {
        for command in batch.cancel() {
            cancelPendingCompletion(command)
        }
    }

    private func receiveLoop() {
        queue.async { [weak self] in
            guard let self else { return }
            let connection = self.state.withLock { $0.connection }
            connection?.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
                guard let self else { return }
                if let data, !data.isEmpty {
                    self.queue.async {
                        self.state.withLock {
                            $0.parser.append(data)
                        }
                        self.processBuffer()
                    }
                }
                if error == nil && !isComplete {
                    self.receiveLoop()
                } else {
                    self.queue.async {
                        let finishError: any Error = error ?? RedisError.notConnected
                        self.completePendingCommands(with: finishError)
                        self.state.withLock {
                            $0.parser = RESPParser()
                        }
                        self.finishMonitor(with: finishError)
                        self.finishPubSub(with: finishError)
                    }
                    self.updateConnectionState(isConnected: false, lastError: error?.localizedDescription)
                }
            }
        }
    }

    private func completePendingCommands(with error: any Error) {
        let pendingCompletions = state.withLock {
            $0.takeResponseCommands()
        }
        for completion in pendingCompletions {
            completion.complete(.failure(error))
        }
    }

    /// Cancels the connection from any thread: the state swap below is
    /// `Mutex`-guarded, `NWConnection.cancel()` is safe off the callback
    /// queue, and already-completed continuations no-op on the redundant
    /// finish calls.
    func cancelConnection(error: any Error = RedisError.notConnected) {
        let (connection, handshakeTask) = state.withLock {
            let connection = $0.connection
            let handshakeTask = $0.handshakeTask
            $0.connection = nil
            $0.handshakeTask = nil
            $0.parser = RESPParser()
            return (connection, handshakeTask)
        }
        handshakeTask?.cancel()
        connection?.cancel()
        completePendingCommands(with: error)
        finishMonitor(with: error)
        finishPubSub(with: error)
    }

    /// Task-cancellation path: tear down immediately on the cancelling
    /// thread instead of deferring to the connection queue, mirroring
    /// `disconnect`.
    func cancelConnectionForCancellation() {
        cancelConnection(error: CancellationError())
        updateConnectionState(isConnected: false)
    }

    func startReceiving() {
        receiveLoop()
    }

    private func processBuffer() {
        let completedCommands: [(PendingCommand, RESPValue)]
        let pushedMessages: [RESPValue]
        let monitorLines: [String]
        let monitorFailure: any Error?
        let pubSubMessages: [RedisPubSubPush]
        let protocolFailure: any Error?
        (completedCommands, pushedMessages, monitorLines, monitorFailure, pubSubMessages, protocolFailure) = state.withLock {
            var completedCommands: [(PendingCommand, RESPValue)] = []
            var pushedMessages: [RESPValue] = []
            var monitorLines: [String] = []
            var monitorFailure: any Error?
            var pubSubMessages: [RedisPubSubPush] = []
            var protocolFailure: any Error?
            do {
                while let message = try $0.parser.parse() {
                    switch message {
                    case .response(let value):
                        if let pendingResponse = $0.dequeueResponse() {
                            if let completion = pendingResponse.command {
                                completedCommands.append((completion, value))
                            }
                        } else if $0.isMonitoring, let line = value.string {
                            // Unsolicited MONITOR output: no in-flight request.
                            monitorLines.append(line)
                        } else if $0.isMonitoring, case .error(let message) = value {
                            monitorFailure = RedisError.commandError(message)
                        } else if $0.isPubSub, let push = RedisPubSubPush(response: value) {
                            // Unsolicited pub/sub message: no in-flight request.
                            pubSubMessages.append(push)
                        }
                    case .push(let value):
                        // Unsolicited RESP3 push: never matches an in-flight request.
                        pushedMessages.append(value)
                    }
                }
                $0.parser.compact()
            } catch {
                // A hard protocol violation: the stream is desynchronized and
                // more data can never fix it, so fail everything and reconnect.
                let pending = $0.takeResponseCommands()
                $0.parser = RESPParser()
                let failure = RedisError.commandError("RESP protocol error: \(error.localizedDescription)")
                for completion in pending {
                    completion.complete(.failure(failure))
                }
                if $0.isMonitoring {
                    monitorFailure = failure
                }
                if $0.isPubSub {
                    pubSubMessages = []
                }
                protocolFailure = error
            }
            return (completedCommands, pushedMessages, monitorLines, monitorFailure, pubSubMessages, protocolFailure)
        }

        for (completion, value) in completedCommands {
            completion.complete(.success(value))
        }

        if !monitorLines.isEmpty {
            let continuation = state.withLock { $0.monitorContinuation }
            for line in monitorLines {
                continuation?.yield(line)
            }
        }
        if let monitorFailure {
            finishMonitor(with: monitorFailure)
        }

        if !pubSubMessages.isEmpty {
            let continuation = state.withLock { $0.pubSubContinuation }
            for message in pubSubMessages {
                continuation?.yield(message)
            }
        }

        if let protocolFailure {
            cancelConnection(
                error: RedisError.commandError("RESP protocol error: \(protocolFailure.localizedDescription)"))
        }

        guard !pushedMessages.isEmpty else { return }
        let handler = state.withLock { $0.pushHandler }
        for message in pushedMessages {
            if let handler {
                handler(message)
            } else {
                AppLogger.redis.debug("received unsolicited RESP3 push message")
            }
        }
    }

}
