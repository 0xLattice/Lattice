import Foundation
import Crypto
import Multikey
import cashew

public struct CryptoUtils {
    public static let signatureDomain = "lattice-tx-v1:"

    // MARK: - Key Generation (Ed25519 default)

    /// A new key pair of the given type, as hex: the private key, and the
    /// public key in Multikey form. Nil for a type Lattice does not sign with.
    public static func generateKeyPair(keyType: KeyType) -> (privateKey: String, publicKey: String)? {
        switch keyType {
        case .ed25519:
            return generateKeyPair()
        case .slhDSASHA2128s:
            let privateKey = SLHDSASHA2128s.generatePrivateKey()
            let publicKey = Data(privateKey.suffix(SLHDSASHA2128s.publicKeySize))
            return (privateKey.hexString, Multikey(keyType: .slhDSASHA2128s, keyBytes: publicKey).encode().hexString)
        default:
            return nil
        }
    }

    /// The Multikey public key of a private key of the given type.
    public static func publicKey(forPrivateKeyHex privateKeyHex: String, keyType: KeyType) -> String? {
        guard let privateKey = Data(hex: privateKeyHex) else { return nil }
        let publicKey: Data?
        switch keyType {
        case .ed25519:
            publicKey = (try? Curve25519.Signing.PrivateKey(rawRepresentation: privateKey))?.publicKey.rawRepresentation
        case .slhDSASHA2128s:
            publicKey = SLHDSASHA2128s.publicKey(forPrivateKey: privateKey)
        default:
            publicKey = nil
        }
        return publicKey.map { Multikey(keyType: keyType, keyBytes: $0).encode().hexString }
    }

    public static func generateKeyPair() -> (privateKey: String, publicKey: String) {
        let privateKey = Curve25519.Signing.PrivateKey()
        let pubKeyData = privateKey.publicKey.rawRepresentation
        let privKeyData = privateKey.rawRepresentation
        let mk = Multikey(keyType: .ed25519, keyBytes: pubKeyData)
        return (privKeyData.hexString, mk.encode().hexString)
    }

    // MARK: - Signing

    /// Signs with a key of the given type. An SLH-DSA-SHA2-128s private key
    /// is the 64 bytes `SK.seed || SK.prf || PK.seed || PK.root`.
    public static func sign(message: String, privateKeyHex: String, keyType: KeyType) -> String? {
        switch keyType {
        case .ed25519:
            return sign(message: message, privateKeyHex: privateKeyHex)
        case .slhDSASHA2128s:
            guard let privateKey = Data(hex: privateKeyHex) else { return nil }
            return SLHDSASHA2128s.signature(for: signaturePayload(message), privateKey: privateKey)?.hexString
        default:
            return nil
        }
    }

    public static func sign(message: String, privateKeyHex: String) -> String? {
        guard let privateKeyData = Data(hex: privateKeyHex),
              let privateKey = try? Curve25519.Signing.PrivateKey(rawRepresentation: privateKeyData) else {
            return nil
        }
        let messageData = signaturePayload(message)
        guard let signature = try? privateKey.signature(for: messageData) else { return nil }
        return signature.hexString
    }

    // MARK: - Signature rule by key type

    /// How a signature under a key is judged.
    public enum SignatureRule: Sendable, Equatable {
        case ed25519
        case slhDSASHA2128s
        /// A key type with no verification rule: any signature under it is
        /// accepted. This is what lets a later release give such a type a
        /// rule without splitting from nodes that lack it: the new rule only
        /// narrows what they already accept. Until then, whoever knows such
        /// a key's bytes can sign for its address.
        case unverified
    }

    /// The rule for a key, or nil when it is not a canonical key: lowercase
    /// hex of a minimally encoded unsigned varint type code, then the key
    /// bytes.
    public static func signatureRule(forPublicKeyHex hex: String) -> SignatureRule? {
        guard let data = Data(hex: hex), data.hexString == hex,
              let code = minimalVarint(prefixOf: data) else { return nil }
        switch code {
        case KeyType.ed25519.rawValue: return .ed25519
        case KeyType.slhDSASHA2128s.rawValue: return .slhDSASHA2128s
        default: return .unverified
        }
    }

    /// The unsigned varint `data` starts with, nil unless it is complete,
    /// fits 64 bits and is spelled in the fewest bytes.
    private static func minimalVarint(prefixOf data: Data) -> UInt64? {
        var value: UInt64 = 0
        var shift: UInt64 = 0
        for byte in data {
            let bits = UInt64(byte & 0x7f)
            guard shift < 64, (bits << shift) >> shift == bits else { return nil }
            value |= bits << shift
            if byte & 0x80 == 0 {
                // A final zero byte after others is a longer spelling.
                return (byte == 0 && shift > 0) ? nil : value
            }
            shift += 7
        }
        return nil
    }

    // MARK: - Verification (dispatches by key type in Multikey encoding)

    public static func verify(message: String, signature: String, publicKeyHex: String) -> Bool {
        guard let sigData = Data(hex: signature),
              sigData.hexString == signature else { return false }
        let messageData = signaturePayload(message)

        // Exactly ONE accepted key encoding: Multikey. The pre-genesis legacy
        // branch that also accepted a bare 32-byte Ed25519 hex key gave the
        // same key two valid encodings on live consensus surface — fail closed
        // on anything that is not canonical Multikey.
        guard let (mk, canonical) = multikey(fromHex: publicKeyHex),
              canonical == publicKeyHex else {
            return false
        }
        return verifyWithMultikey(mk, message: messageData, signature: sigData)
    }

    /// `Multikey.decode(fromHex:)` and the key's `hexEncoded`: Multikey reads
    /// hex exactly as `Data(hex:)` does and spells it as `hexString` does,
    /// so these are the same values, without formatting a string per byte.
    static func multikey(fromHex hex: String) -> (key: Multikey, hex: String)? {
        guard let data = Data(hex: hex), let key = try? Multikey.decode(from: data) else { return nil }
        return (key, key.encode().hexString)
    }

    static func signaturePayload(_ message: String) -> Data {
        var data = Data(signatureDomain.utf8)
        data.append(contentsOf: message.utf8)
        return data
    }

    private static func verifyWithMultikey(_ mk: Multikey, message: Data, signature: Data) -> Bool {
        switch mk.keyType {
        case .ed25519:
            guard mk.keyBytes.count == 32,
                  let pubKey = try? Curve25519.Signing.PublicKey(rawRepresentation: mk.keyBytes),
                  signature.count == 64 else { return false }
            return pubKey.isValidSignature(signature, for: message)
        case .slhDSASHA2128s:
            return SLHDSASHA2128s.isValidSignature(signature, for: message, publicKey: mk.keyBytes)
        default:
            return false
        }
    }

    // MARK: - Address derivation

    /// Derive an address from a public key.
    /// Returns the CID of the PublicKey struct — consistent with the on-chain
    /// address format used since the original protocol design.
    public static func createAddress(from publicKey: String) -> String {
        let publicKey = multikey(fromHex: publicKey)?.hex ?? publicKey
        // known-valid local node; CID computation cannot fail (no Float/Double fields)
        return try! HeaderImpl<PublicKey>(node: PublicKey(key: publicKey)).rawCID
    }

    /// Cheap structural pre-check: `address` is a canonical CIDv1 / dag-cbor /
    /// sha2-256 (32-byte) CID — the shape `createAddress(from:)` produces. This
    /// is necessary but NOT sufficient: a structurally valid CID for any other
    /// content also passes. Callers that disburse value MUST additionally bind
    /// the address to a public key via ``isAddress(_:of:)``. That shape,
    /// spelled canonically, is exactly the standard CID
    /// (`CIDIdentity.isStandard`).
    public static func isValidAddress(_ address: String) -> Bool {
        CIDIdentity.isStandard(address)
    }

    /// Confirm `address` is the CID of the `PublicKey` for `publicKeyHex` — i.e.
    /// it round-trips through the exact construction path ``createAddress(from:)``
    /// uses. A structurally-valid CID for any other content fails here. Fail
    /// closed: also require the structural check so a malformed `publicKeyHex`
    /// that happens to derive a matching string cannot slip through.
    public static func isAddress(_ address: String, of publicKeyHex: String) -> Bool {
        guard isValidAddress(address) else { return false }
        return createAddress(from: publicKeyHex) == address
    }

    // MARK: - Hashing

    public static func sha256(_ input: String) -> String {
        Data(SHA256.hash(data: Data(input.utf8))).hexString
    }
}

public extension Data {
    init?(hex: String) {
        guard let data = hexBytes(hex) else { return nil }
        self = data
    }

    /// Lowercase, two digits per byte: what `String(format: "%02x")` spells.
    var hexString: String {
        String(unsafeUninitializedCapacity: count * 2) { buffer in
            var index = 0
            for byte in self {
                buffer[index] = hexDigit(byte >> 4)
                buffer[index + 1] = hexDigit(byte & 0x0f)
                index += 2
            }
            return index
        }
    }
}

@inline(__always)
private func hexDigit(_ value: UInt8) -> UInt8 {
    value < 10 ? value &+ UInt8(ascii: "0") : value &- 10 &+ UInt8(ascii: "a")
}

@inline(__always)
private func hexValue(_ digit: UInt8) -> UInt8? {
    switch digit {
    case UInt8(ascii: "0")...UInt8(ascii: "9"): digit &- UInt8(ascii: "0")
    case UInt8(ascii: "a")...UInt8(ascii: "f"): digit &- UInt8(ascii: "a") &+ 10
    case UInt8(ascii: "A")...UInt8(ascii: "F"): digit &- UInt8(ascii: "A") &+ 10
    default: nil
    }
}

/// `Data(hex:)`. Text of ASCII hex digits alone, after an optional `0x`, is
/// read a byte at a time. Anything else takes the Character-wise parse,
/// which is what defines the result: it counts Characters, and
/// `UInt8(_:radix:)` also takes a sign (`+f`, `-0`). On ASCII hex digits
/// the two agree.
package func hexBytes(_ hex: String) -> Data? {
    var digits = Substring(hex).utf8
    if digits.starts(with: "0x".utf8) { digits = digits.dropFirst(2) }
    if digits.allSatisfy({ hexValue($0) != nil }) {
        guard digits.count % 2 == 0 else { return nil }
        var data = Data(count: digits.count / 2)
        data.withUnsafeMutableBytes { bytes in
            var index = digits.startIndex
            for offset in 0..<bytes.count {
                let high = hexValue(digits[index])!
                index = digits.index(after: index)
                bytes[offset] = high << 4 | hexValue(digits[index])!
                index = digits.index(after: index)
            }
        }
        return data
    }
    let clean = hex.hasPrefix("0x") ? String(hex.dropFirst(2)) : hex
    guard clean.count % 2 == 0 else { return nil }
    var data = Data(capacity: clean.count / 2)
    var index = clean.startIndex
    while index < clean.endIndex {
        let next = clean.index(index, offsetBy: 2)
        guard let byte = UInt8(clean[index..<next], radix: 16) else { return nil }
        data.append(byte)
        index = next
    }
    return data
}
