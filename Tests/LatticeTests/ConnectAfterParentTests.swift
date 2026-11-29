import Foundation
import XCTest
@testable import Lattice
@testable import LatticePrimitives
@testable import LatticeImport
import cashew

/// Serves a store except for the CIDs it withholds.
private struct Withholding: Fetcher {
    let backing: StorableFetcher
    let withheld: Set<String>

    func fetch(rawCid: String) async throws -> Data {
        if withheld.contains(rawCid) { throw FetcherError.notFound(rawCid) }
        return try await backing.fetch(rawCid: rawCid)
    }
}

/// Blocks executed in order: a block connected after its parent's verdict
/// reads the parent, and the spec they share, from that verdict, and gets the
/// verdict the reads would give.
final class ConnectAfterParentTests: XCTestCase {
    private struct Chain {
        let fetcher: StorableFetcher
        var tree: ChainTree
        /// Genesis's three descendants, in order, and their hashes.
        let blocks: [Block]
        let hashes: [String]
        let specCID: String

        mutating func job(_ index: Int) throws -> ConnectJob {
            try XCTUnwrap(tree.connectJob(for: hashes[index], grind: nil))
        }

        mutating func connect(_ index: Int, after previous: ConnectVerdict?) async throws -> ConnectVerdict {
            let verdict = await ChainTree.connect(try job(index), after: previous, fetcher: fetcher)
            XCTAssertNotNil(verdict.connectedBlock)
            XCTAssertNotNil(tree.applyConnect(verdict).update)
            return verdict
        }

        func withholding(_ cids: Set<String>) -> Withholding {
            Withholding(backing: fetcher, withheld: cids)
        }
    }

    private func chain() async throws -> Chain {
        let fetcher = StorableFetcher()
        let genesis = try await AdmissionFixture.makeGenesis(fetcher: fetcher, timestamp: 1_000)
        var tree = try await TreeDriver.tree(genesis: genesis, context: testChainContext(), fetcher: fetcher)
        var blocks: [Block] = []
        for index in 1...3 {
            let block = try await AdmissionFixture.makeChild(
                of: blocks.last ?? genesis, fetcher: fetcher, timestamp: 1_000 + Int64(index) * 1_000, nonce: UInt64(index)
            )
            let inserted = try await TreeDriver.insert(block, into: &tree, fetcher: fetcher)
            XCTAssertNotNil(inserted.update, "\(inserted)")
            blocks.append(block)
        }
        return Chain(
            fetcher: fetcher, tree: tree, blocks: blocks,
            hashes: try blocks.map { try BlockHeader(node: $0).rawCID }, specCID: genesis.spec.rawCID
        )
    }

    private func assertSameVerdict(_ verdict: ConnectVerdict, _ expected: ConnectVerdict, file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertNotNil(verdict.connectedBlock, file: file, line: line)
        XCTAssertEqual(verdict.connectedBlock, expected.connectedBlock, file: file, line: line)
        XCTAssertEqual(verdict.stateDiff, expected.stateDiff, file: file, line: line)
        XCTAssertEqual(
            try verdict.materializedPostState.map { try LatticeStateHeader(node: $0).rawCID },
            try expected.materializedPostState.map { try LatticeStateHeader(node: $0).rawCID },
            file: file, line: line
        )
    }

    func testABlockAfterItsParentsVerdictNeedsTheParentNotFetched() async throws {
        var chain = try await chain()
        let first = try await chain.connect(0, after: nil)
        let job = try chain.job(1)
        let withholding = chain.withholding([chain.hashes[0]])

        let alone = await ChainTree.connect(job, fetcher: withholding)
        XCTAssertEqual(alone.retryFailure, .unavailableEvidence, "without the verdict, the parent is read")

        let after = await ChainTree.connect(job, after: first, fetcher: withholding)
        try assertSameVerdict(after, await ChainTree.connect(job, fetcher: chain.fetcher))
    }

    func testTheSpecIsHandedOnFromBlockToBlock() async throws {
        var chain = try await chain()
        let first = try await chain.connect(0, after: nil)
        let second = try await chain.connect(1, after: first)
        let job = try chain.job(2)
        let withholding = chain.withholding([chain.hashes[1], chain.specCID])

        let alone = await ChainTree.connect(job, fetcher: withholding)
        XCTAssertEqual(alone.retryFailure, .unavailableEvidence, "without the verdict, the parent and spec are read")

        let after = await ChainTree.connect(job, after: second, fetcher: withholding)
        try assertSameVerdict(after, await ChainTree.connect(job, fetcher: chain.fetcher))
    }

    func testAVerdictForAnotherBlockIsNotTakenForTheParent() async throws {
        var chain = try await chain()
        let first = try await chain.connect(0, after: nil)
        let second = try await chain.connect(1, after: first)
        let job = try chain.job(2)
        let withholding = chain.withholding([chain.hashes[1]])

        let notParent = await ChainTree.connect(job, after: first, fetcher: withholding)
        XCTAssertEqual(notParent.retryFailure, .unavailableEvidence, "the first block is not the third's parent")
        let parent = await ChainTree.connect(job, after: second, fetcher: withholding)
        XCTAssertNotNil(parent.connectedBlock)
    }

    func testAnInvalidBlockIsInvalidWithItsParentInHand() async throws {
        var chain = try await chain()
        let first = try await chain.connect(0, after: nil)
        let forged = try await TreeDriver.forgedPostState(of: chain.blocks[1], seed: "after-parent", fetcher: chain.fetcher)
        let forgedHash = try BlockHeader(node: forged).rawCID
        let inserted = try await TreeDriver.insert(forged, into: &chain.tree, fetcher: chain.fetcher)
        XCTAssertNotNil(inserted.update, "\(inserted)")
        let job = try XCTUnwrap(chain.tree.connectJob(for: forgedHash, grind: nil))

        let alone = await ChainTree.connect(job, fetcher: chain.fetcher)
        let after = await ChainTree.connect(job, after: first, fetcher: chain.fetcher)
        XCTAssertTrue(alone.provesInvalid)
        XCTAssertTrue(after.provesInvalid)
        XCTAssertNil(after.connectedBlock)
    }
}
