import XCTest
@testable import LatticePrimitives
import Multikey
import cashew
import Foundation

/// `Vectors/slh-dsa.json`: a fixed SLH-DSA-SHA2-128s key, its address, and
/// signatures by it over a message and over a transaction, with the signed
/// transaction's DAG-CBOR. Signing is deterministic, so the file regenerates
/// byte for byte on every host. Conventions are those of
/// `ConformanceVectorTests`.
final class SLHDSAConformanceVectorTests: XCTestCase {
    struct File: Codable {
        let version: Int
        let spec: String
        let description: String
        let vectors: [Vector]
    }

    struct Vector: Codable {
        let name: String
        let scheme: String
        var skSeed: String?
        var skPrf: String?
        var pkSeed: String?
        var privateKey: String?
        var publicKeySLHDSAHex: String?
        var publicKey: String
        var address: String?
        var message: String?
        var signedBytesHex: String?
        var signature: String?
        var transactionBodyDagCborHex: String?
        var transactionBodyCid: String?
        var dagCborHex: String?
        var cid: String?
        var valid: Bool?
    }

    func testSLHDSAVectors() throws {
        let committed: File = try ConformanceVectorTests.load("slh-dsa.json", orEmpty: File.self)
        XCTAssertTrue(GoldenFile.isRegenerating || committed.vectors.contains { $0.valid == false })
        for vector in committed.vectors {
            switch vector.scheme {
            case "key":
                XCTAssertEqual(
                    CryptoUtils.publicKey(forPrivateKeyHex: try XCTUnwrap(vector.privateKey), keyType: .slhDSASHA2128s),
                    vector.publicKey, vector.name
                )
                XCTAssertEqual(CryptoUtils.createAddress(from: vector.publicKey), vector.address, vector.name)
            case "message":
                let message = try XCTUnwrap(vector.message)
                XCTAssertEqual(CryptoUtils.signaturePayload(message).hexString, vector.signedBytesHex, vector.name)
                XCTAssertEqual(
                    CryptoUtils.verify(
                        message: message, signature: try XCTUnwrap(vector.signature), publicKeyHex: vector.publicKey
                    ),
                    vector.valid, vector.name
                )
            case "transaction":
                let bytes = try XCTUnwrap(Data(hex: try XCTUnwrap(vector.dagCborHex)))
                let transaction = try DagCBOR.decode(Transaction.self, from: bytes)
                XCTAssertEqual(try DagCBOR.encode(transaction), bytes, vector.name)
                XCTAssertEqual(try HeaderImpl(node: transaction).rawCID, vector.cid, vector.name)
                let body = try DagCBOR.decode(
                    TransactionBody.self,
                    from: try XCTUnwrap(Data(hex: try XCTUnwrap(vector.transactionBodyDagCborHex)))
                )
                XCTAssertEqual(transaction.body.rawCID, vector.transactionBodyCid, vector.name)
                XCTAssertEqual(
                    TransactionSigning.verify(
                        body: body, bodyCID: transaction.body.rawCID,
                        signature: try XCTUnwrap(transaction.signatures[vector.publicKey]),
                        publicKeyHex: vector.publicKey
                    ),
                    vector.valid, vector.name
                )
            default:
                XCTFail("unknown scheme \(vector.scheme)")
            }
        }
        try ConformanceVectorTests.assertRegenerates(Self.generate(), "slh-dsa.json")
    }

    static func generate() throws -> File {
        let skSeed = Data(0x00..<0x10), skPrf = Data(0x10..<0x20), pkSeed = Data(0x20..<0x30)
        let privateKey = Data(SLHDSASHA2128s.keyGenInternal(
            skSeed: [UInt8](skSeed), skPrf: [UInt8](skPrf), pkSeed: [UInt8](pkSeed)
        ))
        let rawPublicKey = Data(privateKey.suffix(SLHDSASHA2128s.publicKeySize))
        let publicKey = Multikey(keyType: .slhDSASHA2128s, keyBytes: rawPublicKey).hexEncoded
        let address = CryptoUtils.createAddress(from: publicKey)
        var vectors: [Vector] = []

        var key = Vector(name: "key", scheme: "key", publicKey: publicKey)
        key.skSeed = skSeed.hexString
        key.skPrf = skPrf.hexString
        key.pkSeed = pkSeed.hexString
        key.privateKey = privateKey.hexString
        key.publicKeySLHDSAHex = rawPublicKey.hexString
        key.address = address
        vectors.append(key)

        let message = "hello lattice"
        let signature = try XCTUnwrap(
            CryptoUtils.sign(message: message, privateKeyHex: privateKey.hexString, keyType: .slhDSASHA2128s)
        )
        func messageVector(_ name: String, message: String, signature: String, publicKey: String, valid: Bool) -> Vector {
            var vector = Vector(name: name, scheme: "message", publicKey: publicKey)
            vector.message = message
            vector.signedBytesHex = CryptoUtils.signaturePayload(message).hexString
            vector.signature = signature
            vector.valid = valid
            return vector
        }
        vectors.append(messageVector("message/valid", message: message, signature: signature, publicKey: publicKey, valid: true))
        vectors.append(messageVector(
            "message/tampered-message", message: message + "!", signature: signature, publicKey: publicKey, valid: false
        ))
        vectors.append(messageVector(
            "message/signature-one-byte-short", message: message, signature: String(signature.dropLast(2)),
            publicKey: publicKey, valid: false
        ))
        let ed25519 = try ConformanceVectorTests.parties().alice.publicKey
        vectors.append(messageVector(
            "message/under-ed25519-key", message: message, signature: signature, publicKey: ed25519, valid: false
        ))

        let body = TransactionBody(
            accountActions: [AccountAction(owner: address, delta: -100)],
            actions: [], depositActions: [], receiptActions: [], withdrawalActions: [],
            signers: [address], nonce: 0, chainPath: ["Nexus"]
        )
        let bodyHeader = try HeaderImpl<TransactionBody>(node: body)
        let transactionSignature = try XCTUnwrap(TransactionSigning.sign(
            body: body, bodyCID: bodyHeader.rawCID, privateKeyHex: privateKey.hexString, keyType: .slhDSASHA2128s
        ))
        let transaction = Transaction(signatures: [publicKey: transactionSignature], body: bodyHeader)
        var signed = Vector(name: "transaction/signed", scheme: "transaction", publicKey: publicKey)
        signed.message = TransactionSigning.preimage(body: body, bodyCID: bodyHeader.rawCID)
        signed.transactionBodyDagCborHex = try DagCBOR.encode(body).hexString
        signed.transactionBodyCid = bodyHeader.rawCID
        signed.dagCborHex = try DagCBOR.encode(transaction).hexString
        signed.cid = try HeaderImpl(node: transaction).rawCID
        signed.valid = true
        vectors.append(signed)

        return File(
            version: ConformanceVectorTests.vectorVersion,
            spec: "docs/spec.md#71-signature-verification",
            description: "SLH-DSA-SHA2-128s (FIPS 205, pure, empty context, deterministic) over "
                + "signedBytes = UTF8(\"lattice-tx-v1:\" || message). The public key is Multikey with code 0x1220. "
                + "In a transaction the signature is a CBOR byte string, not hex text; \"transaction/signed\" "
                + "carries the whole transaction (dagCborHex) and its message is the lattice-tx-v1 envelope.",
            vectors: vectors
        )
    }
}
