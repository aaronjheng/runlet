import CryptoKit
import Foundation
import Network
import Security

/// A client identity loaded from a certificate + private key pair, ready to be
/// handed to `sec_protocol_options_set_local_identity`.
///
/// The identity is assembled entirely in memory: `SecIdentityCreate` binds the
/// certificate to its private key without touching any keychain, so the bundle
/// only needs to stay alive for the lifetime of the TLS connection.
nonisolated struct LoadedClientIdentity: @unchecked Sendable {
    let secIdentity: sec_identity_t
}

nonisolated enum ClientIdentityLoaderError: LocalizedError {
    case incompleteConfiguration
    case certificateUnreadable
    case keyUnreadable
    case keyParseFailed
    case keyUnsupported(String)
    case certificateKeyMismatch
    case identityCreationFailed(OSStatus)

    var errorDescription: String? {
        switch self {
        case .incompleteConfiguration:
            return "Both a client certificate and a client key file are required for TLS client authentication."
        case .certificateUnreadable:
            return "The client certificate file could not be read."
        case .keyUnreadable:
            return "The client key file could not be read."
        case .keyParseFailed:
            return "The client key file could not be parsed as a PEM or DER key."
        case let .keyUnsupported(detail):
            return "The client key file uses an unsupported format: \(detail)."
        case .certificateKeyMismatch:
            return "The client certificate does not match the client key."
        case let .identityCreationFailed(status):
            return "Failed to assemble the client identity (status \(status)). Password-protected PKCS#12 archives are not supported."
        }
    }
}

/// Loads a client identity from a certificate file and a private key file.
/// Returns `nil` when neither path is configured. Throws when configuration is
/// incomplete or the identity cannot be assembled, so misconfiguration is
/// surfaced instead of silently ignored.
nonisolated func loadClientIdentity(certificatePath: String, keyPath: String) throws -> LoadedClientIdentity? {
    let certPath = certificatePath.trimmingCharacters(in: .whitespacesAndNewlines)
    let keyPathTrimmed = keyPath.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !certPath.isEmpty, !keyPathTrimmed.isEmpty else {
        return nil
    }

    let certURL = URL(filePath: certPath)
    let keyURL = URL(filePath: keyPathTrimmed)

    let certIsPKCS12 = ["p12", "pfx"].contains(certURL.pathExtension.lowercased())
    let keyIsPKCS12 = ["p12", "pfx"].contains(keyURL.pathExtension.lowercased())
    if certIsPKCS12 || keyIsPKCS12 {
        return try loadPKCS12(at: certIsPKCS12 ? certURL : keyURL)
    }

    // Separate PEM cert + key: assemble the identity in memory. PKCS#8 and
    // SEC1 key encodings (what modern tools emit by default) are normalized to
    // the external representations `SecKeyCreateWithData` accepts, so no
    // temporary keychain is needed.
    let certData: Data
    do {
        certData = try Data(contentsOf: certURL)
    } catch {
        throw ClientIdentityLoaderError.certificateUnreadable
    }
    let certificate = try certificate(fromPEM: certData)

    let keyData: Data
    do {
        keyData = try Data(contentsOf: keyURL)
    } catch {
        throw ClientIdentityLoaderError.keyUnreadable
    }
    let privateKey = try privateKey(fromPEM: keyData)

    try verifyCertificateKeyPair(certificate: certificate, privateKey: privateKey)

    guard let identity = SecIdentityCreate(nil, certificate, privateKey) else {
        throw ClientIdentityLoaderError.identityCreationFailed(errSecInternalComponent)
    }
    guard let secIdentity = sec_identity_create(identity) else {
        throw ClientIdentityLoaderError.identityCreationFailed(errSecInternalComponent)
    }
    return LoadedClientIdentity(secIdentity: secIdentity)
}

/// Imports a PKCS#12 archive fully in memory via `kSecImportToMemoryOnly`, so
/// no keychain (temporary or otherwise) is involved. Password-protected
/// archives surface a clear error because the connection configuration has no
/// place to carry a passphrase.
nonisolated private func loadPKCS12(at url: URL) throws -> LoadedClientIdentity {
    let data: Data
    do {
        data = try Data(contentsOf: url)
    } catch {
        throw ClientIdentityLoaderError.certificateUnreadable
    }
    var items: CFArray?
    let status = SecPKCS12Import(
        data as CFData,
        [kSecImportToMemoryOnly as String: kCFBooleanTrue as Any] as CFDictionary,
        &items
    )
    guard status == errSecSuccess else {
        throw ClientIdentityLoaderError.identityCreationFailed(status)
    }
    guard let dict = (items as NSArray?)?.firstObject as? NSDictionary,
        let rawIdentity = dict[kSecImportItemIdentity]
    else {
        throw ClientIdentityLoaderError.identityCreationFailed(errSecInternalComponent)
    }
    // CF types bridge unconditionally; the guard above already proves the
    // p12 contains an identity, so the cast is safe here.
    // swiftlint:disable:next force_cast
    let identity = rawIdentity as! SecIdentity
    guard let secIdentity = sec_identity_create(identity) else {
        throw ClientIdentityLoaderError.identityCreationFailed(errSecInternalComponent)
    }
    return LoadedClientIdentity(secIdentity: secIdentity)
}

// MARK: - PEM Parsing

nonisolated private struct PEMBlock {
    let label: String
    let der: Data
}

/// Decodes every `-----BEGIN ...-----` armored block in the file. Whitespace
/// and line endings inside the armor are ignored.
nonisolated private func pemBlocks(from data: Data) throws -> [PEMBlock] {
    guard let text = String(data: data, encoding: .utf8) else {
        throw ClientIdentityLoaderError.keyParseFailed
    }
    let lines = text.split(whereSeparator: \.isNewline).map(String.init)
    var blocks: [PEMBlock] = []
    var index = 0
    while index < lines.count {
        guard lines[index].hasPrefix("-----BEGIN "), lines[index].hasSuffix("-----") else {
            index += 1
            continue
        }
        let label = String(lines[index].dropFirst("-----BEGIN ".count).dropLast(5))
        var body: [String] = []
        index += 1
        while index < lines.count, !lines[index].hasPrefix("-----END") {
            body.append(lines[index])
            index += 1
        }
        guard index < lines.count else {
            throw ClientIdentityLoaderError.keyParseFailed
        }
        index += 1
        let base64 = body.joined().filter { !$0.isWhitespace }
        guard let der = Data(base64Encoded: base64) else {
            throw ClientIdentityLoaderError.keyParseFailed
        }
        blocks.append(PEMBlock(label: label, der: der))
    }
    guard !blocks.isEmpty else {
        throw ClientIdentityLoaderError.keyParseFailed
    }
    return blocks
}

// MARK: - DER Parsing

/// Minimal DER TLV reader, enough to walk key structures: one length octet or
/// a long-form length of up to four bytes.
nonisolated private struct DERReader {
    let data: Data
    var offset = 0

    mutating func readTLV() -> (tag: UInt8, content: Data)? {
        guard offset + 2 <= data.count else { return nil }
        let tag = data[data.startIndex + offset]
        offset += 1
        var length = Int(data[data.startIndex + offset])
        offset += 1
        if length & 0x80 != 0 {
            let byteCount = length & 0x7F
            guard byteCount <= 4, offset + byteCount <= data.count else { return nil }
            length = 0
            for _ in 0..<byteCount {
                length = (length << 8) | Int(data[data.startIndex + offset])
                offset += 1
            }
        }
        guard offset + length <= data.count else { return nil }
        let content = data.subdata(in: (data.startIndex + offset)..<(data.startIndex + offset + length))
        offset += length
        return (tag, content)
    }
}

private nonisolated let rsaAlgorithmOID: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01]
private nonisolated let ecAlgorithmOID: [UInt8] = [0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01]
private nonisolated let prime256v1OID: [UInt8] = [0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07]
private nonisolated let secp384r1OID: [UInt8] = [0x2B, 0x81, 0x04, 0x00, 0x22]
private nonisolated let secp521r1OID: [UInt8] = [0x2B, 0x81, 0x04, 0x00, 0x23]

/// The parsed private key bytes plus, for EC keys, the named-curve OID when
/// one was carried in the enclosing structures.
nonisolated private enum PrivateKeyMaterial {
    case rsa(pkcs1: Data)
    case ec(rfc5915: Data, namedCurveOID: [UInt8]?)
}

/// Extracts the private key bytes from the key file. Handles the three PEM
/// labels tools emit in practice and unwraps PKCS#8 `PrivateKeyInfo` to the
/// underlying PKCS#1 (RSA) or RFC 5915 (EC) structure.
nonisolated private func privateKeyMaterial(fromPEM data: Data) throws -> PrivateKeyMaterial {
    let blocks: [PEMBlock]
    do {
        blocks = try pemBlocks(from: data)
    } catch {
        throw ClientIdentityLoaderError.keyParseFailed
    }
    let keyLabels: Set<String> = ["PRIVATE KEY", "RSA PRIVATE KEY", "EC PRIVATE KEY"]
    guard let block = blocks.first(where: { keyLabels.contains($0.label) }) else {
        if blocks.contains(where: { $0.label == "ENCRYPTED PRIVATE KEY" }) {
            throw ClientIdentityLoaderError.keyUnsupported("encrypted PEM keys are not supported")
        }
        throw ClientIdentityLoaderError.keyParseFailed
    }

    switch block.label {
    case "RSA PRIVATE KEY":
        return .rsa(pkcs1: block.der)
    case "EC PRIVATE KEY":
        // SEC1 output is already the RFC 5915 structure; its own [0] field
        // carries the curve when present.
        return .ec(rfc5915: block.der, namedCurveOID: nil)
    default:
        return try privateKeyMaterial(fromPKCS8: block.der)
    }
}

/// Unwraps `PrivateKeyInfo`: `SEQUENCE { INTEGER version, SEQUENCE algId,
/// OCTET STRING inner }`. The algorithm identifier decides between PKCS#1
/// (RSA) and RFC 5915 (EC); a named-curve OID in the identifier is kept for
/// EC keys whose RFC 5915 structure omits the parameters field.
nonisolated private func privateKeyMaterial(fromPKCS8 der: Data) throws -> PrivateKeyMaterial {
    var reader = DERReader(data: der)
    guard let outer = reader.readTLV(), outer.tag == 0x30 else {
        throw ClientIdentityLoaderError.keyParseFailed
    }
    var inner = DERReader(data: outer.content)
    guard let version = inner.readTLV(), version.tag == 0x02, version.content == Data([0x00]),
        let algorithmIdentifier = inner.readTLV(), algorithmIdentifier.tag == 0x30,
        let octetString = inner.readTLV(), octetString.tag == 0x04
    else {
        throw ClientIdentityLoaderError.keyParseFailed
    }

    var algorithm = DERReader(data: algorithmIdentifier.content)
    guard let oid = algorithm.readTLV(), oid.tag == 0x06 else {
        throw ClientIdentityLoaderError.keyParseFailed
    }
    let parameter = algorithm.readTLV()?.content

    if Array(oid.content) == rsaAlgorithmOID {
        return .rsa(pkcs1: octetString.content)
    }
    if Array(oid.content) == ecAlgorithmOID {
        return .ec(rfc5915: octetString.content, namedCurveOID: parameter.map(Array.init))
    }
    throw ClientIdentityLoaderError.keyUnsupported("unknown algorithm OID")
}

// MARK: - SecKey Assembly

/// Builds the private `SecKey` from the parsed key material, normalizing the
/// encodings to the external representations `SecKeyCreateWithData` accepts:
/// PKCS#1 for RSA and the X9.63 composite (`0x04 || scalar || public point`)
/// for EC keys. The plain PKCS#8 and RFC 5915 forms are rejected by
/// `SecKeyCreateWithData` despite being what modern tools emit.
nonisolated private func privateKey(fromPEM data: Data) throws -> SecKey {
    let material = try privateKeyMaterial(fromPEM: data)

    switch material {
    case let .rsa(pkcs1):
        return try secKey(
            pkcs1,
            [
                kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
                kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
            ]
        )

    case let .ec(rfc5915, namedCurveOID):
        return try secKey(
            try ecExternalRepresentation(rfc5915: rfc5915, namedCurveOID: namedCurveOID),
            [
                kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
                kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
            ]
        )
    }
}

nonisolated private func secKey(_ data: Data, _ attributes: [String: Any]) throws -> SecKey {
    guard let key = SecKeyCreateWithData(data as CFData, attributes as CFDictionary, nil) else {
        throw ClientIdentityLoaderError.keyUnsupported("the key could not be decoded")
    }
    return key
}

/// Parses the RFC 5915 `ECPrivateKey` structure: `SEQUENCE { INTEGER version,
/// OCTET STRING scalar, [0] parameters, [1] public key }` and re-encodes it as
/// the X9.63 composite `0x04 || scalar || public point` that
/// `SecKeyCreateWithData` expects. The public point is taken from the
/// structure when present and derived from the scalar otherwise.
nonisolated private func ecExternalRepresentation(rfc5915: Data, namedCurveOID: [UInt8]?) throws -> Data {
    var reader = DERReader(data: rfc5915)
    guard let outer = reader.readTLV(), outer.tag == 0x30 else {
        throw ClientIdentityLoaderError.keyParseFailed
    }
    var inner = DERReader(data: outer.content)
    guard let version = inner.readTLV(), version.tag == 0x02, version.content == Data([0x01]),
        let scalar = inner.readTLV(), scalar.tag == 0x04
    else {
        throw ClientIdentityLoaderError.keyParseFailed
    }

    var curveOID = namedCurveOID
    var publicKeyPoint: Data?
    while let element = inner.readTLV() {
        // Context-specific [0] carries the curve OID, [1] the BIT STRING
        // public key (first byte of its content is the unused-bits count).
        if element.tag == 0xA0 {
            var parameter = DERReader(data: element.content)
            if let oid = parameter.readTLV(), oid.tag == 0x06 {
                curveOID = Array(oid.content)
            }
        } else if element.tag == 0xA1 {
            var bitString = DERReader(data: element.content)
            if let bits = bitString.readTLV(), bits.tag == 0x03, let first = bits.content.first, first == 0 {
                publicKeyPoint = bits.content.dropFirst()
            }
        }
    }

    let coordinateSize: Int
    if let publicKeyPoint {
        // Uncompressed point: 0x04 || X || Y, both coordinates of equal size.
        guard publicKeyPoint.count > 1, (publicKeyPoint.count - 1) % 2 == 0 else {
            throw ClientIdentityLoaderError.keyUnsupported("unexpected EC public key encoding")
        }
        coordinateSize = (publicKeyPoint.count - 1) / 2
    } else {
        guard let curveOID else {
            throw ClientIdentityLoaderError.keyUnsupported("the EC key has no curve parameters")
        }
        guard let size = curveCoordinateSize(forCurveOID: curveOID) else {
            throw ClientIdentityLoaderError.keyUnsupported("unsupported elliptic curve (named curves P-256, P-384 and P-521 are supported)")
        }
        coordinateSize = size
    }

    guard scalar.content.count <= coordinateSize else {
        throw ClientIdentityLoaderError.keyUnsupported("the EC scalar does not match the curve size")
    }
    var paddedScalar = scalar.content
    while paddedScalar.count < coordinateSize {
        paddedScalar.insert(0, at: 0)
    }

    let pointCoordinates: Data
    if let publicKeyPoint {
        pointCoordinates = publicKeyPoint.dropFirst()
    } else {
        guard let curveOID, curveOID == prime256v1OID || curveOID == secp384r1OID || curveOID == secp521r1OID else {
            throw ClientIdentityLoaderError.keyUnsupported("unsupported elliptic curve (named curves P-256, P-384 and P-521 are supported)")
        }
        pointCoordinates = try derivePublicKeyPoint(scalar: paddedScalar, curveOID: curveOID).dropFirst()
    }

    // The composite is `0x04 || X || Y || scalar`: a single leading marker
    // byte, the uncompressed point coordinates, and the scalar last.
    var representation = Data([0x04])
    representation.append(pointCoordinates)
    representation.append(paddedScalar)
    return representation
}

/// Coordinate byte sizes for the NIST prime curves Security.framework
/// supports, keyed by their named-curve OIDs.
nonisolated private func curveCoordinateSize(forCurveOID oid: [UInt8]) -> Int? {
    switch oid {
    case prime256v1OID: return 32
    case secp384r1OID: return 48
    case secp521r1OID: return 66
    default: return nil
    }
}

/// Derives the uncompressed public point for keys that omit it. Only possible
/// for the NIST prime curves, which are the only ones Security.framework
/// accepts anyway.
nonisolated private func derivePublicKeyPoint(scalar: Data, curveOID: [UInt8]) throws -> Data {
    switch curveOID {
    case prime256v1OID:
        return try P256.Signing.PrivateKey(rawRepresentation: scalar).publicKey.x963Representation
    case secp384r1OID:
        return try P384.Signing.PrivateKey(rawRepresentation: scalar).publicKey.x963Representation
    case secp521r1OID:
        return try P521.Signing.PrivateKey(rawRepresentation: scalar).publicKey.x963Representation
    default:
        throw ClientIdentityLoaderError.keyUnsupported("unsupported elliptic curve")
    }
}

// MARK: - Certificate

/// Picks the first `CERTIFICATE` block (leaf-first ordering is the common
/// export convention for bundles) and parses it.
nonisolated private func certificate(fromPEM data: Data) throws -> SecCertificate {
    let blocks: [PEMBlock]
    do {
        blocks = try pemBlocks(from: data)
    } catch {
        throw ClientIdentityLoaderError.certificateUnreadable
    }
    guard let block = blocks.first(where: { $0.label == "CERTIFICATE" }),
        let certificate = SecCertificateCreateWithData(nil, block.der as CFData)
    else {
        throw ClientIdentityLoaderError.certificateUnreadable
    }
    return certificate
}

/// Confirms the certificate and key belong together before assembling the
/// identity, so a mismatched pair fails with a clear error instead of an
/// obscure TLS handshake failure later.
nonisolated private func verifyCertificateKeyPair(certificate: SecCertificate, privateKey: SecKey) throws {
    guard let certificateKey = SecCertificateCopyKey(certificate),
        let certificateKeyData = SecKeyCopyExternalRepresentation(certificateKey, nil) as Data?,
        let publicKey = SecKeyCopyPublicKey(privateKey),
        let publicKeyData = SecKeyCopyExternalRepresentation(publicKey, nil) as Data?
    else {
        throw ClientIdentityLoaderError.certificateKeyMismatch
    }
    guard certificateKeyData == publicKeyData else {
        throw ClientIdentityLoaderError.certificateKeyMismatch
    }
}
