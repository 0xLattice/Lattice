import XCTest
@testable import Lattice
@testable import LatticePrimitives
@testable import LatticeValidation
import UInt256
import cashew
import Foundation

/// Signatures under key types that have no verification rule: accepted as
/// they are, so that a later release can give a type a rule and stay on the
/// same chain as nodes without it.
@MainActor
final class UnverifiedKeyTypeTests: XCTestCase {
    /// Type code 0x1221 (varint `a1 24`), which no rule reads, and 32 bytes.
    private static let key = "a124" + String(repeating: "5a", count: 32)
    private static let address = CryptoUtils.createAddress(from: key)

    private func transfer(
        signers: [String] = [address], signatures: [String: String], asByteStrings: Set<String> = []
    ) throws -> Transaction {
        let body = TransactionBody(
            accountActions: [AccountAction(owner: Self.address, delta: -100)],
            actions: [], depositActions: [], receiptActions: [], withdrawalActions: [],
            signers: signers, nonce: 0, chainPath: ["Nexus"]
        )
        return Transaction(
            signatures: signatures, byteStringSignatureKeys: asByteStrings, body: try HeaderImpl(node: body)
        )
    }

    func testAnySignatureUnderAnUnverifiedKeyTypeIsAccepted() throws {
        for value in ["", "not a signature", "00ff"] {
            let transaction = try transfer(signatures: [Self.key: value])
            XCTAssertTrue(transaction.signaturesAreValid(), "text \(value.debugDescription)")
            XCTAssertTrue(transaction.signaturesMatchSigners())
            XCTAssertFalse(transaction.signatureKeyTypesAreVerified)
        }
        let asBytes = try transfer(signatures: [Self.key: "00ff"], asByteStrings: [Self.key])
        XCTAssertTrue(asBytes.signaturesAreValid(), "a byte string")
        let decoded = try DagCBOR.decode(Transaction.self, from: try DagCBOR.encode(asBytes))
        XCTAssertEqual(decoded.byteStringSignatureKeys, [Self.key])
        XCTAssertEqual(try HeaderImpl(node: decoded).rawCID, try HeaderImpl(node: asBytes).rawCID)
    }

    func testAKeyTypeWithARuleElsewhereButNoneHereIsUnverifiedToo() throws {
        // secp256k1, type code 0xe7 (varint `e7 01`).
        let key = "e701" + String(repeating: "02", count: 33)
        let body = TransactionBody(
            accountActions: [], actions: [], depositActions: [], receiptActions: [], withdrawalActions: [],
            signers: [CryptoUtils.createAddress(from: key)], nonce: 0, chainPath: ["Nexus"]
        )
        let transaction = Transaction(signatures: [key: "00"], body: try HeaderImpl(node: body))
        XCTAssertTrue(transaction.signaturesAreValid())
        XCTAssertTrue(transaction.signaturesMatchSigners())
    }

    func testAKeyThatIsNotCanonicalIsRefused() throws {
        let bytes = String(repeating: "5a", count: 32)
        for (key, why) in [
            ("A124" + bytes, "uppercase hex"),
            ("a1a400" + bytes, "a type code spelled in more bytes than it needs"),
            ("a1", "a type code that never ends"),
            ("ffffffffffffffffffff01" + bytes, "a type code over 64 bits"),
            ("zz", "not hex"),
        ] {
            let transaction = try transfer(
                signers: [CryptoUtils.createAddress(from: key)], signatures: [key: "00"]
            )
            XCTAssertFalse(transaction.signaturesAreValid(), why)
        }
    }

    /// A transaction written with another spelling of a key never arrives:
    /// it does not decode.
    func testAKeyWrittenInAnotherSpellingDoesNotDecode() throws {
        struct Written: Encodable {
            struct Entry: Encodable {
                let key: String
                let value: String
            }
            let signatures: [Entry]
            let body: HeaderImpl<TransactionBody>
        }
        let body = try transfer(signatures: [:]).body
        for key in [Self.key.uppercased(), "E701" + String(repeating: "02", count: 33)] {
            let written = try DagCBOR.encode(Written(signatures: [.init(key: key, value: "00")], body: body))
            let decoded = try? DagCBOR.decode(Transaction.self, from: written)
            XCTAssertFalse(decoded?.signaturesAreValid() ?? false, key)
        }
    }

    func testAnUnverifiedKeySignsOnlyForItsOwnAddress() throws {
        let ed25519 = CryptoUtils.generateKeyPair()
        let victim = CryptoUtils.createAddress(from: ed25519.publicKey)
        let alone = try transfer(signers: [victim], signatures: [Self.key: "00"])
        XCTAssertFalse(alone.signaturesMatchSigners(), "it cannot stand in for another account's key")
        let beside = try transfer(signers: [victim, Self.address], signatures: [Self.key: "00"])
        XCTAssertFalse(beside.signaturesMatchSigners(), "nor leave another signer's signature out")
    }

    func testAnEd25519SignatureIsStillVerified() throws {
        let ed25519 = CryptoUtils.generateKeyPair()
        let transaction = try transfer(
            signers: [CryptoUtils.createAddress(from: ed25519.publicKey)],
            signatures: [ed25519.publicKey: String(repeating: "00", count: 64)]
        )
        XCTAssertFalse(transaction.signaturesAreValid())
        XCTAssertTrue(transaction.signatureKeyTypesAreVerified)
    }

    func testABlockAcceptsATransferUnderAnUnverifiedKeyType() async throws {
        let genesisTimestamp: Int64 = 1_800_000_000_000
        let fetcher = StorableFetcher()
        let premine = TransactionBody(
            accountActions: [AccountAction(owner: Self.address, delta: 1000)],
            actions: [], depositActions: [], receiptActions: [], withdrawalActions: [],
            signers: [], nonce: 0, chainPath: ["Nexus"]
        )
        let genesis = try await buildAndStoreGenesis(
            spec: ChainSpec.test(premine: 1000),
            transactions: [Transaction(signatures: [:], body: try HeaderImpl(node: premine))],
            timestamp: genesisTimestamp, target: UInt256(1000), fetcher: fetcher
        )
        let block = try await buildAndStoreBlock(
            previous: genesis, transactions: [try transfer(signatures: [Self.key: "anything"])],
            timestamp: genesisTimestamp + 60_000, target: UInt256(1000), nonce: 1,
            rewardRecipient: Self.address, fetcher: fetcher
        )
        let valid = try await block.validateNexus(
            fetcher: fetcher,
            validationContext: ValidationContext(nowMilliseconds: genesisTimestamp + 120_000)
        ).0
        XCTAssertTrue(valid)
    }
}
