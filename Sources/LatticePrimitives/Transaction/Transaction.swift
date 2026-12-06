import cashew
import Foundation
import Multikey

let TRANSACTION_BODY_PROPERTY = "body"
let TRANSACTION_PROPERTIES = Set([TRANSACTION_BODY_PROPERTY])

/// One `signatures` entry. Its `value` is on the wire either as a text
/// string (the hex of an Ed25519 signature) or as a CBOR byte string (an
/// SLH-DSA-SHA2-128s signature, which as hex would cost a block twice its
/// 7,856 bytes). Which form an entry has is part of the transaction: it
/// decodes and re-encodes as written, and the signature rule accepts each key
/// type in its one form only.
///
/// Through a coder other than DAG-CBOR a byte-string entry is written as its
/// base64 and reads back as text: only DAG-CBOR round-trips it.
struct SignatureEntry: Codable {
    let key: String
    /// The text as written, or the lowercase hex of the bytes.
    let value: String
    let isByteString: Bool

    init(key: String, value: String, isByteString: Bool = false) {
        self.key = key
        self.value = value
        self.isByteString = isByteString
    }

    enum CodingKeys: String, CodingKey {
        case key, value
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(key, forKey: .key)
        if isByteString, let bytes = Data(hex: value) {
            try container.encode(DagCBORByteString(bytes), forKey: .value)
        } else {
            try container.encode(value, forKey: .value)
        }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        key = try container.decode(String.self, forKey: .key)
        if let text = try? container.decode(String.self, forKey: .value) {
            value = text
            isByteString = false
        } else {
            value = try container.decode(DagCBORByteString.self, forKey: .value).bytes.hexString
            isByteString = true
        }
    }
}

public struct Transaction {
    /// Public-key hex to signature hex, one entry per signing key.
    public let signatures: [String: String]
    /// The keys of `signatures` whose signature is written as a CBOR byte
    /// string, not as hex text.
    public let byteStringSignatureKeys: Set<String>
    public let body: HeaderImpl<TransactionBody>

    /// Each signature takes the form its key type signs in: a byte string
    /// under an SLH-DSA-SHA2-128s key, hex text under any other.
    public init(signatures: [String: String], body: HeaderImpl<TransactionBody>) {
        let byteStringKeys = Set(signatures.filter { key, value in
            CryptoUtils.multikey(fromHex: key)?.key.keyType == .slhDSASHA2128s && Data(hex: value) != nil
        }.keys)
        self.init(signatures: signatures, byteStringSignatureKeys: byteStringKeys, body: body)
    }

    init(signatures: [String: String], byteStringSignatureKeys: Set<String>, body: HeaderImpl<TransactionBody>) {
        if let normalized = Self.normalized(signatures, byteStringKeys: byteStringSignatureKeys) {
            self.signatures = normalized.signatures
            self.byteStringSignatureKeys = normalized.byteStringKeys
        } else {
            self.signatures = signatures
            self.byteStringSignatureKeys = byteStringSignatureKeys
        }
        self.body = body
    }

    enum CodingKeys: String, CodingKey {
        case signatures, body
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        let sortedSigs = signatures.sorted { $0.key < $1.key }
            .map { SignatureEntry(key: $0.key, value: $0.value, isByteString: byteStringSignatureKeys.contains($0.key)) }
        try container.encode(sortedSigs, forKey: .signatures)
        try container.encode(body, forKey: .body)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let entries = try container.decode([SignatureEntry].self, forKey: .signatures)
        var decodedSignatures: [String: String] = [:]
        var byteStringKeys: Set<String> = []
        for entry in entries {
            let key = Self.normalizedPublicKey(entry.key, isByteString: entry.isByteString)
            let value = Data(hex: entry.value)?.hexString ?? entry.value
            if decodedSignatures[key] != nil {
                throw DecodingError.dataCorruptedError(
                    forKey: .signatures,
                    in: container,
                    debugDescription: "duplicate signature key"
                )
            }
            decodedSignatures[key] = value
            if entry.isByteString { byteStringKeys.insert(key) }
        }
        signatures = decodedSignatures
        byteStringSignatureKeys = byteStringKeys
        body = try container.decode(HeaderImpl<TransactionBody>.self, forKey: .body)
    }

    /// Whether a block with this timestamp accepts how these signatures are
    /// encoded: a byte-string signature only from
    /// `CryptoUtils.slhDSAActivationTimestamp` on. It applies to every
    /// transaction in a block, a genesis block's included. Before that
    /// timestamp a transaction is therefore exactly what it was before the
    /// byte-string form existed.
    public func signatureEncodingsAreAccepted(atBlockTimestamp timestamp: Int64) -> Bool {
        byteStringSignatureKeys.isEmpty || timestamp >= CryptoUtils.slhDSAActivationTimestamp
    }

    /// The key type's one signature form: a byte string for
    /// SLH-DSA-SHA2-128s, hex text for every other.
    package static func signatureForm(isByteString: Bool, fitsKey publicKeyHex: String) -> Bool {
        let signsInBytes = CryptoUtils.multikey(fromHex: publicKeyHex)?.key.keyType == .slhDSASHA2128s
        return isByteString == signsInBytes
    }

    /// A key in its canonical Multikey spelling. A text entry under an
    /// SLH-DSA-SHA2-128s key keeps its key as written: nodes from before
    /// that key type existed did not parse such a key, and a transaction they
    /// decoded (in a genesis, whose signatures are not checked) must decode
    /// to the same thing now.
    private static func normalizedPublicKey(_ value: String, isByteString: Bool) -> String {
        guard let (key, hex) = CryptoUtils.multikey(fromHex: value) else { return value }
        if key.keyType == .slhDSASHA2128s && !isByteString { return value }
        return hex
    }

    /// `normalized` for signatures that are all hex text.
    package static func normalized(_ signatures: [String: String]) -> [String: String]? {
        normalized(signatures, byteStringKeys: [])?.signatures
    }

    package static func normalized(
        _ signatures: [String: String],
        byteStringKeys: Set<String>
    ) -> (signatures: [String: String], byteStringKeys: Set<String>)? {
        var result: [String: String] = [:]
        var resultByteStringKeys: Set<String> = []
        for (rawKey, rawSignature) in signatures {
            let isByteString = byteStringKeys.contains(rawKey)
            let key = normalizedPublicKey(rawKey, isByteString: isByteString)
            guard result[key] == nil else { return nil }
            result[key] = Data(hex: rawSignature)?.hexString ?? rawSignature
            if isByteString { resultByteStringKeys.insert(key) }
        }
        return (result, resultByteStringKeys)
    }

}

extension Transaction: Node {
    public func get(property: PathSegment) -> (any cashew.Header)? {
        if property == TRANSACTION_BODY_PROPERTY { return body }
        return nil
    }

    public func properties() -> Set<PathSegment> {
        return TRANSACTION_PROPERTIES
    }

    public func set(properties: [PathSegment : any cashew.Header]) -> Transaction {
        return Self(signatures: signatures, byteStringSignatureKeys: byteStringSignatureKeys, body: properties[TRANSACTION_BODY_PROPERTY] as? HeaderImpl<TransactionBody> ?? body)
    }
}
