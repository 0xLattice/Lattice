import XCTest
@testable import Lattice
@testable import LatticePrimitives
@testable import LatticeValidation
import Multikey
import UInt256
import cashew
import Foundation

/// Transactions signed with SLH-DSA-SHA2-128s keys: what verifies, how the
/// signature is encoded, and from which block timestamp a chain accepts them.
@MainActor
final class HashBasedSignatureTests: XCTestCase {
    private static let activation = CryptoUtils.slhDSAActivationTimestamp

    /// One key and one signed transfer for the whole suite: signing takes
    /// seconds in a debug build.
    private struct Signed {
        let key: (privateKey: String, publicKey: String)
        let address: String
        let body: TransactionBody
        let transaction: Transaction
    }

    private static let signed: Signed = {
        let key = CryptoUtils.generateKeyPair(keyType: .slhDSASHA2128s)!
        let address = CryptoUtils.createAddress(from: key.publicKey)
        let body = TransactionBody(
            accountActions: [AccountAction(owner: address, delta: -100)],
            actions: [], depositActions: [], receiptActions: [], withdrawalActions: [],
            signers: [address], nonce: 0, chainPath: ["Nexus"]
        )
        let header = try! HeaderImpl<TransactionBody>(node: body)
        let signature = TransactionSigning.sign(body: body, privateKeyHex: key.privateKey, keyType: .slhDSASHA2128s)!
        return Signed(
            key: key, address: address, body: body,
            transaction: Transaction(signatures: [key.publicKey: signature], body: header)
        )
    }()

    // MARK: - Keys and signatures

    func testAKeyIsMultikeyWithTheRegisteredCodeAndDerivesToItsPublicKey() {
        let key = Self.signed.key
        XCTAssertTrue(key.publicKey.hasPrefix("a024"), "varint of 0x1220, slhdsa-sha2-128s-pub")
        XCTAssertEqual(key.publicKey.count, 4 + 64)
        XCTAssertEqual(key.privateKey.count, 128)
        XCTAssertEqual(
            CryptoUtils.publicKey(forPrivateKeyHex: key.privateKey, keyType: .slhDSASHA2128s), key.publicKey
        )
        XCTAssertTrue(CryptoUtils.isAddress(Self.signed.address, of: key.publicKey))
    }

    func testATransactionSignatureVerifiesOnlyForItsBodyAndKey() throws {
        let signed = Self.signed
        let signature = try XCTUnwrap(signed.transaction.signatures[signed.key.publicKey])
        XCTAssertEqual(signature.count, 2 * 7_856)
        XCTAssertTrue(signed.transaction.signaturesAreValid())
        XCTAssertTrue(signed.transaction.signaturesMatchSigners())

        let otherBody = TransactionBody(
            accountActions: [AccountAction(owner: signed.address, delta: -101)],
            actions: [], depositActions: [], receiptActions: [], withdrawalActions: [],
            signers: [signed.address], nonce: 0, chainPath: ["Nexus"]
        )
        let moved = Transaction(
            signatures: signed.transaction.signatures, body: try HeaderImpl(node: otherBody)
        )
        XCTAssertFalse(moved.signaturesAreValid(), "a signature does not carry over to another body")

        let ed25519 = CryptoUtils.generateKeyPair()
        let underEd25519 = Transaction(signatures: [ed25519.publicKey: signature], body: signed.transaction.body)
        XCTAssertFalse(underEd25519.signaturesAreValid(), "an Ed25519 key does not accept it")

        let truncated = Transaction(
            signatures: [signed.key.publicKey: String(signature.dropLast(2))], body: signed.transaction.body
        )
        XCTAssertFalse(truncated.signaturesAreValid(), "a signature one byte short is refused")
    }

    // MARK: - Encoding

    func testTheSignatureIsEncodedAsBytesAndDecodesToTheSameTransaction() throws {
        let signed = Self.signed
        let signature = try XCTUnwrap(Data(hex: try XCTUnwrap(signed.transaction.signatures[signed.key.publicKey])))
        let encoded = try DagCBOR.encode(signed.transaction)

        // A byte string of 7,856 bytes: major type 2, two-byte length 0x1eb0.
        let byteString = Data([0x59, 0x1e, 0xb0]) + signature
        XCTAssertNotNil(encoded.range(of: byteString))
        XCTAssertLessThan(encoded.count, 7_856 + 200, "the signature costs its own size, not twice it")

        let decoded = try DagCBOR.decode(Transaction.self, from: encoded)
        XCTAssertEqual(decoded.signatures, signed.transaction.signatures)
        XCTAssertEqual(decoded.byteStringSignatureKeys, [signed.key.publicKey])
        XCTAssertEqual(try HeaderImpl(node: decoded).rawCID, try HeaderImpl(node: signed.transaction).rawCID)
        XCTAssertTrue(TransactionSigning.verify(
            body: signed.body, bodyCID: decoded.body.rawCID,
            signature: try XCTUnwrap(decoded.signatures[signed.key.publicKey]),
            publicKeyHex: signed.key.publicKey
        ))
    }

    /// A transaction as it would be written with `value` of the other form.
    private struct Respelled<Value: Encodable>: Encodable {
        struct Entry: Encodable {
            let key: String
            let value: Value
        }
        let signatures: [Entry]
        let body: HeaderImpl<TransactionBody>
    }

    /// A transaction read from `bytes`, with the suite's body attached so the
    /// signature rules can run.
    private func transaction(decoding bytes: Data) throws -> Transaction {
        try DagCBOR.decode(Transaction.self, from: bytes)
            .set(properties: [TRANSACTION_BODY_PROPERTY: Self.signed.transaction.body])
    }

    func testEachKeyTypeVerifiesInOneSignatureFormOnly() throws {
        let signed = Self.signed
        let signatureHex = try XCTUnwrap(signed.transaction.signatures[signed.key.publicKey])

        // SLH-DSA: valid as a byte string, not as hex text.
        let slhAsBytes = try DagCBOR.encode(signed.transaction)
        XCTAssertTrue(try transaction(decoding: slhAsBytes).signaturesAreValid())
        let slhAsHex = try DagCBOR.encode(Respelled(
            signatures: [.init(key: signed.key.publicKey, value: signatureHex)], body: signed.transaction.body
        ))
        let slhAsHexDecoded = try transaction(decoding: slhAsHex)
        XCTAssertEqual(try DagCBOR.encode(slhAsHexDecoded), slhAsHex, "it re-encodes as written")
        XCTAssertFalse(slhAsHexDecoded.signaturesAreValid(), "an SLH-DSA signature written as hex is invalid")

        // Ed25519: valid as hex text, as it always was, not as a byte string.
        let ed25519 = CryptoUtils.generateKeyPair()
        let ed25519Signature = try XCTUnwrap(
            TransactionSigning.sign(bodyHeader: signed.transaction.body, privateKeyHex: ed25519.privateKey)
        )
        let ed25519AsHex = try DagCBOR.encode(Respelled(
            signatures: [.init(key: ed25519.publicKey, value: ed25519Signature)], body: signed.transaction.body
        ))
        XCTAssertEqual(
            try DagCBOR.encode(Transaction(signatures: [ed25519.publicKey: ed25519Signature], body: signed.transaction.body)),
            ed25519AsHex, "Ed25519 signatures stay hex strings"
        )
        XCTAssertTrue(try transaction(decoding: ed25519AsHex).signaturesAreValid())
        let ed25519AsBytes = try DagCBOR.encode(Respelled(
            signatures: [.init(
                key: ed25519.publicKey, value: DagCBORByteString(try XCTUnwrap(Data(hex: ed25519Signature)))
            )],
            body: signed.transaction.body
        ))
        let ed25519AsBytesDecoded = try transaction(decoding: ed25519AsBytes)
        XCTAssertEqual(try DagCBOR.encode(ed25519AsBytesDecoded), ed25519AsBytes, "it re-encodes as written")
        XCTAssertFalse(ed25519AsBytesDecoded.signaturesAreValid(), "an Ed25519 signature written as bytes is invalid")
    }

    /// Before this key type existed a node did not parse an SLH-DSA key, so a
    /// text entry under one was kept as written, whatever its spelling. It
    /// still is: such a transaction decodes to the same bytes and CID.
    func testATextEntryUnderAnSLHDSAKeyDecodesAsItDidBeforeTheKeyTypeExisted() throws {
        let signed = Self.signed
        let uppercased = "A024" + signed.key.publicKey.dropFirst(4)
        let written = try DagCBOR.encode(Respelled(
            signatures: [
                .init(key: uppercased, value: "not a signature"),
                .init(key: signed.key.publicKey, value: "00"),
            ],
            body: signed.transaction.body
        ))
        let decoded = try DagCBOR.decode(Transaction.self, from: written)
        XCTAssertEqual(decoded.signatures, [uppercased: "not a signature", signed.key.publicKey: "00"])
        XCTAssertEqual(try DagCBOR.encode(decoded), written)
        XCTAssertTrue(decoded.signatureEncodingsAreAccepted(atBlockTimestamp: Self.activation - 1))
    }

    // MARK: - Activation

    /// A root chain whose genesis, at `genesisTimestamp`, premines 1,000 to
    /// the SLH-DSA key's address.
    private func chain(genesisTimestamp: Int64) async throws -> (fetcher: StorableFetcher, genesis: Block) {
        let fetcher = StorableFetcher()
        let premine = TransactionBody(
            accountActions: [AccountAction(owner: Self.signed.address, delta: 1000)],
            actions: [], depositActions: [], receiptActions: [], withdrawalActions: [],
            signers: [], nonce: 0, chainPath: ["Nexus"]
        )
        let genesis = try await buildAndStoreGenesis(
            spec: ChainSpec.test(premine: 1000),
            transactions: [Transaction(signatures: [:], body: try HeaderImpl(node: premine))],
            timestamp: genesisTimestamp, target: UInt256(1000), fetcher: fetcher
        )
        return (fetcher, genesis)
    }

    private func blockIsValid(carryingTheTransferAt timestamp: Int64) async throws -> Bool {
        let (fetcher, genesis) = try await chain(genesisTimestamp: Self.activation - 60_000)
        let block = try await buildAndStoreBlock(
            previous: genesis, transactions: [Self.signed.transaction],
            timestamp: timestamp, target: UInt256(1000), nonce: 1,
            rewardRecipient: Self.signed.address, fetcher: fetcher
        )
        return try await block.validateNexus(
            fetcher: fetcher,
            validationContext: ValidationContext(nowMilliseconds: Self.activation + 60_000)
        ).0
    }

    func testABlockAcceptsTheKeyFromTheActivationTimestampOn() async throws {
        let before = try await blockIsValid(carryingTheTransferAt: Self.activation - 1)
        XCTAssertFalse(before, "one millisecond before activation the block is invalid")
        let at = try await blockIsValid(carryingTheTransferAt: Self.activation)
        XCTAssertTrue(at, "at the activation timestamp the block is valid")
    }

    func testAnEd25519TransferIsAcceptedBeforeAndAfterActivation() async throws {
        for timestamp in [Self.activation - 1, Self.activation] {
            let fixture = try await CoinbaseFixture.make()
            let block = try await buildAndStoreBlock(
                previous: fixture.genesis, transactions: [fixture.transfer(debit: 10).transaction],
                timestamp: timestamp, target: UInt256(1000), nonce: 1,
                rewardRecipient: fixture.payerAddress, fetcher: fixture.fetcher
            )
            let valid = try await block.validateNexus(
                fetcher: fixture.fetcher,
                validationContext: ValidationContext(nowMilliseconds: Self.activation + 60_000)
            ).0
            XCTAssertTrue(valid, "timestamp \(timestamp)")
        }
    }

    /// Genesis transactions are not signature-checked, so the encoding rule
    /// is what keeps a byte-string signature out of a genesis before
    /// activation. A text entry under the same key is the junk a genesis
    /// could always carry, and is accepted as before.
    func testAGenesisCarryingAByteStringSignatureIsInvalidBeforeActivation() async throws {
        for (timestamp, asByteString, expected) in [
            (Self.activation - 1, true, false), (Self.activation, true, true), (Self.activation - 1, false, true),
        ] {
            let fetcher = StorableFetcher()
            let premine = TransactionBody(
                accountActions: [AccountAction(owner: Self.signed.address, delta: 1000)],
                actions: [], depositActions: [], receiptActions: [], withdrawalActions: [],
                signers: [], nonce: 0, chainPath: ["Nexus"]
            )
            let genesis = try await buildAndStoreGenesis(
                spec: ChainSpec.test(premine: 1000),
                transactions: [Transaction(
                    signatures: [Self.signed.key.publicKey: "00"],
                    byteStringSignatureKeys: asByteString ? [Self.signed.key.publicKey] : [],
                    body: try HeaderImpl(node: premine)
                )],
                timestamp: timestamp, target: UInt256(1000), fetcher: fetcher
            )
            let valid = try await genesis.validateGenesis(
                fetcher: fetcher, chainPath: ["Nexus"],
                validationContext: ValidationContext(nowMilliseconds: Self.activation + 60_000)
            ).0
            XCTAssertEqual(valid, expected, "timestamp \(timestamp), byte string \(asByteString)")
        }
    }
}
