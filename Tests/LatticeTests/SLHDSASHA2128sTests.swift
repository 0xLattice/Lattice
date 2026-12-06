import Crypto
import Foundation
import XCTest
@testable import LatticePrimitives

/// SLH-DSA-SHA2-128s against NIST's ACVP known-answer tests for FIPS 205:
/// key generation, deterministic and hedged signing, and verification with
/// every rejection NIST lists (a signature one byte short or long, and a
/// change to R, the FORS part, the hypertree part or the message).
final class SLHDSASHA2128sTests: XCTestCase {
    struct Fixture: Decodable {
        struct KeyGen: Decodable { let tcId: Int; let skSeed, skPrf, pkSeed, sk, pk: Data }
        struct SigGen: Decodable {
            let tcId: Int
            let interface: String
            let sk, message, context: Data
            let additionalRandomness: Data?
            let signatureSHA256: String
        }
        struct SigVer: Decodable {
            let tcId: Int
            let interface: String
            let pk, message, context, signature: Data
            let testPassed: Bool
            let reason: String
        }
        let keyGen: [KeyGen]
        let sigGen: [SigGen]
        let sigVer: [SigVer]
    }

    static let fixture: Fixture = {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/slh-dsa-sha2-128s-acvp.json")
        return try! JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
    }()

    /// The message the internal interface sees: as given for the internal
    /// interface, and `0x00 || len(ctx) || ctx || M` for the external one.
    private func internalMessage(_ interface: String, _ message: Data, _ context: Data) -> [UInt8] {
        interface == "internal" ? [UInt8](message) : [0, UInt8(context.count)] + [UInt8](context) + [UInt8](message)
    }

    func testKeyGenerationMatchesNIST() {
        XCTAssertEqual(Self.fixture.keyGen.count, 2)
        for test in Self.fixture.keyGen {
            let key = SLHDSASHA2128s.keyGenInternal(
                skSeed: [UInt8](test.skSeed), skPrf: [UInt8](test.skPrf), pkSeed: [UInt8](test.pkSeed)
            )
            XCTAssertEqual(Data(key), test.sk, "tcId \(test.tcId)")
            XCTAssertEqual(SLHDSASHA2128s.publicKey(forPrivateKey: test.sk), test.pk, "tcId \(test.tcId)")
        }
    }

    func testSigningMatchesNIST() {
        XCTAssertEqual(Self.fixture.sigGen.count, 4)
        for test in Self.fixture.sigGen {
            let key = [UInt8](test.sk)
            let signature = SLHDSASHA2128s.signInternal(
                message: internalMessage(test.interface, test.message, test.context),
                privateKey: key,
                optRand: test.additionalRandomness.map { [UInt8]($0) } ?? Array(key[32..<48])
            )
            let digest = Data(SHA256.hash(data: signature)).map { String(format: "%02x", $0) }.joined()
            XCTAssertEqual(digest, test.signatureSHA256, "tcId \(test.tcId)")
        }
    }

    func testVerificationMatchesNIST() {
        XCTAssertEqual(Self.fixture.sigVer.count, 28)
        XCTAssertEqual(Self.fixture.sigVer.filter(\.testPassed).count, 4)
        for test in Self.fixture.sigVer {
            let valid = SLHDSASHA2128s.verifyInternal(
                message: internalMessage(test.interface, test.message, test.context),
                signature: [UInt8](test.signature),
                publicKey: [UInt8](test.pk)
            )
            XCTAssertEqual(valid, test.testPassed, "tcId \(test.tcId): \(test.reason)")
        }
    }

    func testASignatureVerifiesOnlyForItsKeyAndMessage() throws {
        let key = SLHDSASHA2128s.generatePrivateKey()
        let publicKey = try XCTUnwrap(SLHDSASHA2128s.publicKey(forPrivateKey: key))
        let message = Data("lattice".utf8)
        let signature = try XCTUnwrap(SLHDSASHA2128s.signature(for: message, privateKey: key))

        XCTAssertEqual(signature.count, 7_856)
        XCTAssertTrue(SLHDSASHA2128s.isValidSignature(signature, for: message, publicKey: publicKey))
        XCTAssertEqual(SLHDSASHA2128s.signature(for: message, privateKey: key), signature, "signing is deterministic")

        XCTAssertFalse(SLHDSASHA2128s.isValidSignature(signature, for: Data("lattice!".utf8), publicKey: publicKey))
        let otherKey = try XCTUnwrap(SLHDSASHA2128s.publicKey(forPrivateKey: SLHDSASHA2128s.generatePrivateKey()))
        XCTAssertFalse(SLHDSASHA2128s.isValidSignature(signature, for: message, publicKey: otherKey))
        XCTAssertFalse(SLHDSASHA2128s.isValidSignature(signature.dropLast(), for: message, publicKey: publicKey))
        XCTAssertFalse(SLHDSASHA2128s.isValidSignature(signature + [0], for: message, publicKey: publicKey))
    }
}
