import Foundation
import XCTest
import UInt256
@testable import Lattice
@testable import LatticePrimitives
@testable import LatticePoW
@testable import LatticeValidation
@testable import LatticeBlockTree
@testable import LatticeImport

/// A tree started at a settled block (`ChainTree.restore(settledAt:)`)
/// answers for every block at or above it exactly as the tree it was taken
/// from (`settledSummary(at:)`), before and after the same facts reach both,
/// and declines what lies below it.
///
/// Over random forked parent chains — extra and stronger grinds, unexecuted
/// and excluded blocks, child commitments with runs (§9.10) and a child chain
/// credited from them — settled at several depths of the canonical chain.
final class SettledRootTests: XCTestCase {
    private let d = "Payments"
    private let rootContext = testChainContext(genesisCID: testCID("settled:block:g"))
    private var childContext: ChainRuntimeContext { testChainContext(path: [DEFAULT_ROOT_DIRECTORY, d]) }

    private static func h(_ name: String) -> String { testCID("settled:block:\(name)") }
    private static func grind(_ name: String) -> String { testCID("settled:work:\(name)") }
    private static let preState = testCID("settled:pre")

    /// One random parent chain and the child chain its commitments secure,
    /// as facts.
    private struct Fixture {
        var parent: [String: String] = [:]
        var height: [String: UInt64] = [:]
        var post: [String: String] = [:]
        var prev: [String: String] = [:]
        var validated: Set<String> = []
        var excluded: Set<String> = []
        var order: [String] = []
        /// Every parent-level fact, one batch each, in arrival order.
        var batches: [BlockImportBatch] = []
        var blockBatch: [String: BlockImportBatch] = [:]
        /// The child chain: its blocks in order, and their batches.
        var childOrder: [String] = []
        var childBatches: [BlockImportBatch] = []
        var nextChild = 0
        var rng: SeededRNG

        init(seed: UInt64) { rng = SeededRNG(seed: seed) }

        mutating func addBlock(_ name: String, parent parentName: String?, directory: String) {
            let height = parentName.map { self.height[$0]! + 1 } ?? 0
            let prev = parentName.map { self.post[$0]! } ?? SettledRootTests.preState
            // Most blocks move state; one that does not produces nothing.
            let post = parentName == nil || Int.random(in: 0..<7, using: &rng) > 0
                ? testCID("settled:post:\(name)") : prev
            var commits: [String: String]? = nil
            if parentName != nil, Int.random(in: 0..<3, using: &rng) == 0 {
                let child = "x\(nextChild)"
                nextChild += 1
                commits = [directory: SettledRootTests.h(child)]
                // The child anchors at its committer's entering state, so the
                // committer's run credits it.
                let childParent = childOrder.last ?? "cg"
                childBatches.append(SettledRootTests.batch(
                    child, parent: childParent, height: UInt64(childOrder.count + 1),
                    post: testCID("settled:post:\(child)"), prev: testCID("settled:post:\(childParent)"),
                    parentState: prev, work: UInt64.random(in: 1...9, using: &rng)
                ))
                childOrder.append(child)
            }
            self.parent[name] = parentName
            self.height[name] = height
            self.post[name] = post
            self.prev[name] = prev
            order.append(name)
            let block = SettledRootTests.batch(
                name, parent: parentName, height: height, post: post, prev: prev,
                commits: commits, work: UInt64.random(in: 1...30, using: &rng)
            )
            blockBatch[name] = block
            batches.append(block)
            if Int.random(in: 0..<10, using: &rng) < 9 || parentName == nil {
                validated.insert(name)
                batches.append(.staged([.validation(ChainValidationFact(blockHash: SettledRootTests.h(name)))]))
            }
            switch Int.random(in: 0..<10, using: &rng) {
            case 0:
                batches.append(SettledRootTests.work(SettledRootTests.grind(name), UInt64.random(in: 31...60, using: &rng), at: name))
            case 1:
                batches.append(SettledRootTests.work(testCID("settled:work2:\(name)"), UInt64.random(in: 1...20, using: &rng), at: name))
            case 2 where parentName != nil && !validated.contains(name):
                excluded.insert(name)
                batches.append(.staged([.exclusion(ChainExclusionFact(blockHash: SettledRootTests.h(name)))]))
            default:
                break
            }
        }

        /// A main line with forks: most blocks extend the newest block, the
        /// rest a recent one.
        mutating func grow(_ count: Int, prefix: String, directory: String, under candidates: [String]) {
            var recent = candidates
            for index in 0..<count {
                let name = "\(prefix)\(index)"
                let parent = Int.random(in: 0..<10, using: &rng) < 7
                    ? recent.last! : recent[Int.random(in: max(0, recent.count - 8)..<recent.count, using: &rng)]
                addBlock(name, parent: parent, directory: directory)
                recent.append(name)
            }
        }
    }

    private static func batch(
        _ name: String, parent: String?, height: UInt64, post: String, prev: String,
        parentState: String? = nil, commits: [String: String]? = nil, work: UInt64
    ) -> BlockImportBatch {
        .staged([
            .block(ChainBlockFact(
                blockHash: h(name), parentBlockHash: parent.map(h), blockHeight: height,
                postStateCID: post, prevStateCID: prev, parentStateCID: parentState,
                specCID: testCID("settled:spec"), target: "1", nextTarget: "1",
                timestamp: Int64(1_000 + height), childCommitments: commits
            )),
            .work(ChainWorkFact(blockHash: h(name), contribution: VerifiedWorkContribution(id: grind(name), work: UInt256(work)))),
        ])
    }

    private static func work(_ id: String, _ work: UInt64, at name: String) -> BlockImportBatch {
        .staged([.work(ChainWorkFact(blockHash: h(name), contribution: VerifiedWorkContribution(id: id, work: UInt256(work))))])
    }

    private func childGenesis() -> BlockImportBatch {
        BlockImportBatch(facts: Self.batch(
            "cg", parent: nil, height: 0, post: testCID("settled:post:cg"), prev: Self.preState, work: 1
        ).facts + [.validation(ChainValidationFact(blockHash: Self.h("cg")))])
    }

    // MARK: - Comparison

    /// Everything a node or peer reads of one block, as one value.
    private func view(_ tree: ChainTree, _ hash: String) -> String {
        guard let meta = tree.getConsensusBlock(hash: hash) else { return "absent" }
        let contributions = meta.workContributions.values.map { "\($0.id)=\($0.work)" }.sorted()
        return [
            "h\(meta.blockHeight) p\(meta.parentBlockHash ?? "-") w\(meta.work)",
            "children \(Set(meta.childHashes).sorted())",
            "grinds \(contributions) runs \(meta.attributedRuns.sorted())",
            "commits \(meta.childCommitments.sorted { $0.key < $1.key })",
            "anchor \(meta.difficultyAnchor.map { "\($0.timestamp)/\($0.target)" } ?? "-")",
            "weight \(tree.forkChoiceWeight(of: hash).map(String.init(describing:)) ?? "-")",
            "subtree \(tree.subtreeWeight(forHash: hash).map(String.init(describing:)) ?? "-")",
            "cumulative \(tree.getCumulativeWork(forHash: hash).map(String.init(describing:)) ?? "-")",
            "canonical \(tree.isCanonical(hash: hash)) executed \(tree.isExecuted(blockHash: hash))",
            "anchored \(tree.hasExecutedAncestry(blockHash: hash)) excluded \(tree.isExcludedRoot(hash))",
            "snapshot \(tree.headerSnapshot(of: hash).map { "\($0)" } ?? "-")",
            "carrier \(tree.nearestCarrier(of: hash, directory: d) ?? "-")",
            "preflight \(tree.transactionPreflightTip(at: hash).snapshot != nil)",
        ].joined(separator: "\n")
    }

    /// The settled tree holds exactly the settled block's subtree, and
    /// answers for it, for its heights and for its tips as the full tree.
    private func assertSame(
        _ full: ChainTree, _ settled: ChainTree, at root: String, summary: SettledRoot,
        _ message: String, file: StaticString = #filePath, line: UInt = #line
    ) {
        let rootHeight = summary.blockHeight
        for hash in full.hashToBlock.keys {
            let above = full.isAncestorOrSelf(root, of: hash) == true
            XCTAssertEqual(settled.contains(blockHash: hash), above, "\(message): holds \(hash)", file: file, line: line)
            if above {
                XCTAssertEqual(view(settled, hash), view(full, hash), "\(message): \(hash)", file: file, line: line)
            }
        }
        XCTAssertEqual(settled.canonicalTip, full.canonicalTip, "\(message): tip", file: file, line: line)
        XCTAssertEqual(settled.heaviestExecutedTip(), full.heaviestExecutedTip(), "\(message): executed tip", file: file, line: line)
        XCTAssertEqual(settled.transactionPreflightTip().snapshot, full.transactionPreflightTip().snapshot, message, file: file, line: line)
        XCTAssertEqual(settled.getHighestBlockHeight(), full.getHighestBlockHeight(), message, file: file, line: line)
        for height in 0...(full.getHighestBlockHeight() + 1) {
            XCTAssertEqual(
                settled.canonicalBlockHash(atHeight: height),
                height >= rootHeight ? full.canonicalBlockHash(atHeight: height) : nil,
                "\(message): height \(height)", file: file, line: line
            )
        }
        // Runs: every committer the settled tree holds or carries.
        let carried = Set((summary.carriers.values.map(\.blockHash))
            + summary.retainedRuns.values.flatMap { $0.map(\.blockHash) })
        for hash in full.hashToBlock.keys where settled.contains(blockHash: hash) || carried.contains(hash) {
            XCTAssertEqual(settled.runWork(of: hash, directory: d), full.runWork(of: hash, directory: d),
                           "\(message): run of \(hash)", file: file, line: line)
            for child in (full.recordedChildCommitments(of: hash) ?? [:]).values {
                XCTAssertEqual(settled.committers(of: child, directory: d),
                               full.committers(of: child, directory: d).filter { settled.contains(blockHash: $0) || carried.contains($0) },
                               "\(message): committers of \(child)", file: file, line: line)
            }
        }
    }

    private func assertSameChild(
        _ full: ChainTree, _ settled: ChainTree, _ message: String,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertEqual(Set(settled.hashToBlock.keys), Set(full.hashToBlock.keys), message, file: file, line: line)
        for hash in full.hashToBlock.keys {
            XCTAssertEqual(view(settled, hash), view(full, hash), "\(message): child \(hash)", file: file, line: line)
        }
        XCTAssertEqual(settled.canonicalTip, full.canonicalTip, "\(message): child tip", file: file, line: line)
    }

    /// Where an executed block on `root`'s ancestry, below it, produced each
    /// state: what the node answers `settledStateHeights` from.
    private func ancestryProduction(_ full: ChainTree, below root: String) -> [String: ClosedRange<UInt64>] {
        var heights: [String: ClosedRange<UInt64>] = [:]
        var current = full.parent(of: root)
        while let block = current {
            if full.hasExecutedAncestry(blockHash: block), let snapshot = full.headerSnapshot(of: block),
               snapshot.postStateCID != snapshot.prevStateCID {
                let height = snapshot.tipHeight
                heights[snapshot.postStateCID] = heights[snapshot.postStateCID].map {
                    min($0.lowerBound, height)...max($0.upperBound, height)
                } ?? height...height
            }
            current = full.parent(of: block)
        }
        return heights
    }

    // MARK: - The property

    func testSettledTreeAnswersAsTheFullTreeAtAndAboveTheSettledBlock() throws {
        for seed in 1...8 as ClosedRange<UInt64> {
            var fixture = Fixture(seed: seed &* 0x5E77_1ED)
            fixture.addBlock("g", parent: nil, directory: d)
            fixture.grow(36, prefix: "b", directory: d, under: ["g"])
            var full = try ChainTree.restore(replaying: fixture.batches, context: rootContext)
            full.serveRuns(for: d)
            let childFacts = [childGenesis()] + fixture.childBatches
            let childFull = try ChainTree.restore(replaying: childFacts, context: childContext, parent: full)

            // Settle at several depths of the executed canonical chain.
            let executed = (1...full.getHighestBlockHeight()).compactMap { full.canonicalBlockHash(atHeight: $0) }
                .filter { full.hasExecutedAncestry(blockHash: $0) }
            guard executed.count >= 4 else { continue }
            let picks = Set([executed[0], executed[1], executed[executed.count / 2], executed[executed.count - 2]])
            for root in picks.sorted() {
                let message = "seed \(seed) root h\(full.height(of: root)!)"
                let summary = try XCTUnwrap(full.settledSummary(at: root, retainingRuns: { _, _ in true }), message)
                let rootHeight = summary.blockHeight
                // Persisted as JSON by the node: the summary round-trips.
                let decoded = try JSONDecoder().decode(SettledRoot.self, from: JSONEncoder().encode(summary))
                XCTAssertEqual(decoded, summary, message)

                // The node passes the batches at or above the settled height;
                // stray facts for blocks below it are skipped, whatever order
                // they come in. Every fact at once restores the same tree.
                let aboveFacts = fixture.batches.filter { batch in
                    guard case .block(let block) = batch.facts[0] else { return true }
                    return block.blockHeight >= rootHeight
                }
                var rng = SeededRNG(seed: seed &+ rootHeight)
                var settled = try ChainTree.restore(
                    settledAt: summary, replaying: aboveFacts.shuffled(using: &rng), context: rootContext
                )
                settled.serveRuns(for: d)
                var everything = try ChainTree.restore(settledAt: summary, facts: fixture.batches.flatMap(\.facts), context: rootContext)
                everything.serveRuns(for: d)
                XCTAssertEqual(settled.settledRootHash, root, message)
                assertSame(full, settled, at: root, summary: summary, "\(message) restored")
                assertSame(full, everything, at: root, summary: summary, "\(message) from every fact")

                // The settled tree reproduces its own summary, and a higher
                // one exactly as the full tree would (a compaction).
                XCTAssertEqual(settled.settledSummary(at: root, retainingRuns: { _, _ in true }), summary, message)
                let higher = executed[executed.count - 1]
                XCTAssertEqual(
                    settled.settledSummary(at: higher, retainingRuns: { _, _ in true }),
                    full.settledSummary(at: higher, retainingRuns: { _, _ in true }), "\(message) compaction"
                )

                // The child level credits the same from either parent.
                var childSettled = try ChainTree.restore(replaying: childFacts, context: childContext, parent: settled)
                assertSameChild(childFull, childSettled, "\(message) child")

                // Parent-state continuity over the states the settled block's
                // ancestry and subtree produced.
                let production = ancestryProduction(full, below: root)
                var continuity = settled.detached()
                continuity.settledStateHeights = { production[$0] }
                let states = [LatticeState.emptyHeader.rawCID] + fixture.order.filter {
                    full.isAncestorOrSelf(Self.h($0), of: root) == true || full.isAncestorOrSelf(root, of: Self.h($0)) == true
                }.map { fixture.post[$0]! }
                for from in states {
                    XCTAssertEqual(continuity.executedSetProduced(stateCID: from), full.executedSetProduced(stateCID: from), "\(message) produced \(from)")
                    for to in states {
                        XCTAssertEqual(continuity.executedSetAdvanced(from: from, to: to), full.executedSetAdvanced(from: from, to: to),
                                       "\(message) advanced \(from) → \(to)")
                    }
                }

                // The same new facts, at and above the settled block, reach
                // both trees: blocks (forks too), grinds, verdicts, and child
                // blocks committed by the new parent blocks.
                var fullNow = full.detached()
                var childFullNow = childFull.detached()
                var more = fixture
                more.batches = []
                more.childBatches = []
                let subtree = fixture.order.filter { full.isAncestorOrSelf(root, of: Self.h($0)) == true }
                more.grow(12, prefix: "n\(rootHeight)-", directory: d, under: subtree)
                for name in subtree.shuffled(using: &rng).prefix(4) {
                    more.batches.append(Self.work(testCID("settled:late:\(name)"), UInt64.random(in: 1...40, using: &more.rng), at: name))
                    if !more.validated.contains(name), !more.excluded.contains(name) {
                        more.validated.insert(name)
                        more.batches.append(.staged([.validation(ChainValidationFact(blockHash: Self.h(name)))]))
                    }
                }
                for (step, batch) in more.batches.enumerated() {
                    let expected = try fullNow.apply(batch)
                    let actual = try settled.apply(batch)
                    XCTAssertEqual(actual?.commit, expected?.commit, "\(message) step \(step) commit")
                    XCTAssertEqual(Set(actual?.weighed ?? []), Set(expected?.weighed ?? []), "\(message) step \(step) weighed")
                    let fromFull = childFullNow.applyParentRun(from: fullNow, directory: d, parentBlocks: Set(expected?.weighed ?? []))
                    let fromSettled = childSettled.applyParentRun(from: settled, directory: d, parentBlocks: Set(actual?.weighed ?? []))
                    XCTAssertEqual(fromSettled.raised, fromFull.raised, "\(message) step \(step) child credit")
                }
                for (step, batch) in more.childBatches.enumerated() {
                    let expected = try childFullNow.apply(batch)
                    let actual = try childSettled.apply(batch)
                    XCTAssertEqual(actual?.commit, expected?.commit, "\(message) child step \(step)")
                    childFullNow.applyParentRun(from: fullNow, directory: d, parentBlocks: [], held: Set(expected?.weighed ?? []))
                    childSettled.applyParentRun(from: settled, directory: d, parentBlocks: [], held: Set(actual?.weighed ?? []))
                }
                assertSame(fullNow, settled, at: root, summary: summary, "\(message) after new facts")
                assertSameChild(childFullNow, childSettled, "\(message) child after new facts")
            }
        }
    }

    // MARK: - Refusals

    /// Only a block that names a parent is settled, and only an executed one.
    func testOnlyAnExecutedBlockAboveGenesisIsSettled() throws {
        var fixture = Fixture(seed: 7)
        fixture.addBlock("g", parent: nil, directory: d)
        fixture.grow(6, prefix: "b", directory: d, under: ["g"])
        let full = try ChainTree.restore(replaying: fixture.batches, context: rootContext)
        XCTAssertNil(full.settledSummary(at: Self.h("g")), "genesis needs no settling")
        XCTAssertNil(full.settledSummary(at: testCID("settled:unknown")))
        for name in fixture.order.dropFirst() {
            XCTAssertEqual(full.settledSummary(at: Self.h(name)) != nil, full.hasExecutedAncestry(blockHash: Self.h(name)), name)
        }
    }

    /// A settled restore without the settled block's own fact, or with a
    /// summary that disagrees with it, is a corrupt store.
    func testSettledRestoreNeedsTheSettledBlocksOwnFact() throws {
        func block(_ name: String, parent: String?, height: UInt64) -> BlockImportBatch {
            BlockImportBatch(facts: Self.batch(
                name, parent: parent, height: height,
                post: testCID("settled:post:\(name)"), prev: parent.map { testCID("settled:post:\($0)") } ?? Self.preState,
                work: 2
            ).facts + [.validation(ChainValidationFact(blockHash: Self.h(name)))])
        }
        let batches = [
            block("g", parent: nil, height: 0), block("b0", parent: "g", height: 1),
            block("b1", parent: "b0", height: 2), block("b2", parent: "b1", height: 3),
        ]
        let full = try ChainTree.restore(replaying: batches, context: rootContext)
        let summary = try XCTUnwrap(full.settledSummary(at: Self.h("b1")))
        XCTAssertThrowsError(try ChainTree.restore(settledAt: summary, replaying: batches.filter { $0 != batches[2] }, context: rootContext)) {
            XCTAssertEqual($0 as? ChainTreeRestoreError, .corruptConsensusGraph)
        }
        let wrongHeight = SettledRoot(
            blockHash: summary.blockHash, parentBlockHash: summary.parentBlockHash, blockHeight: 3,
            anchorTimestamp: 1, anchorTarget: "1", ancestryWork: summary.ancestryWork,
            servedDirectories: [], carriers: [:]
        )
        XCTAssertThrowsError(try ChainTree.restore(settledAt: wrongHeight, replaying: batches, context: rootContext)) {
            XCTAssertEqual($0 as? ChainTreeRestoreError, .corruptConsensusGraph)
        }
        // A parentless block above height 0 is still refused outright: only
        // the settled block is a root above genesis.
        var settled = try ChainTree.restore(settledAt: summary, replaying: batches, context: rootContext)
        XCTAssertEqual(settled.genesisRoots, [Self.h("b1")])
        XCTAssertThrowsError(try settled.apply(Self.batch(
            "orphan-root", parent: nil, height: 5, post: testCID("settled:p"), prev: testCID("settled:q"), work: 3
        )))
        XCTAssertEqual(settled.parent(of: Self.h("b1")), Self.h("b0"), "the settled block still names its parent")
        XCTAssertFalse(settled.contains(blockHash: Self.h("b0")))
        XCTAssertEqual(settled.getCumulativeWork(forHash: Self.h("b2")), full.getCumulativeWork(forHash: Self.h("b2")))
    }

    // MARK: - Real blocks

    /// The admission result a node acts on, as one value.
    private func outcome(_ admission: ChainTreeAdmission) throws -> String {
        switch admission {
        case .applied(let update):
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            let batches = try update.batches.map { String(decoding: try encoder.encode($0), as: UTF8.self) }
            return "applied \(update.blockHash) excluded \(update.excluded) \(batches) commit \(String(describing: update.commit)) weighed \(Set(update.weighed).sorted())"
        case .duplicate(let commit): return "duplicate \(String(describing: commit))"
        case .rejected(let failure): return "rejected \(failure)"
        }
    }

    /// Real blocks under a retargeting schedule (ASERT from the height-1
    /// anchor), weighed from their headers and executed: a tree settled at
    /// height 1, 2 or 3 admits and executes every later header — on the
    /// settled line and on forks above it — with the same results as the
    /// full tree, reading the anchor below it; and declines, as below the
    /// settled block, a header that forks below it.
    func testSettledTreeAdmitsAndExecutesRealBlocksAsTheFullTree() async throws {
        let fetcher = StorableFetcher()
        let spec = ChainSpec.test(targetBlockTime: 1_000, halfLife: 5)
        let genesis = try await buildAndStoreGenesis(
            spec: spec, timestamp: 1_000_000, target: UInt256.max >> 8, fetcher: fetcher
        )
        let context = testChainContext(genesis: genesis)
        var full = try ChainTree.fromGenesis(block: genesis, context: context, spec: spec)
        var batches: [(height: UInt64, batch: BlockImportBatch)] = []
        var rng = SeededRNG(seed: 0x5E77_1ED_B10C)

        func hash(_ block: Block) throws -> String { try BlockHeader(node: block).rawCID }
        func next(_ previous: Block, nonce: UInt64) async throws -> Block {
            // Irregular block times move the target off its anchor.
            try await buildAndStoreBlock(
                previous: previous, timestamp: previous.timestamp + Int64.random(in: 200...3_000, using: &rng),
                nonce: nonce, fetcher: fetcher
            )
        }
        func weigh(_ block: Block, into tree: inout ChainTree) throws -> ChainTreeAdmission {
            let blockHash = try hash(block)
            return tree.insertHeader(
                block, blockHash: blockHash, childIndex: testChildIndex(block),
                work: VerifiedWorkContribution(id: blockHash, work: workForTarget(block.target)),
                validationContext: .current
            )
        }
        func record(_ admission: ChainTreeAdmission, height: UInt64) {
            for batch in admission.update?.batches ?? [] { batches.append((height, batch)) }
        }

        // The full chain: a main line of six blocks and a fork at height 2.
        var line = [genesis]
        for index in 0..<6 {
            let block = try await next(line.last!, nonce: UInt64(index))
            record(try weigh(block, into: &full), height: block.height)
            record(try await TreeDriver.connect(try hash(block), on: &full, fetcher: fetcher), height: block.height)
            line.append(block)
        }
        let lowFork = try await next(line[1], nonce: 100)
        record(try weigh(lowFork, into: &full), height: lowFork.height)
        XCTAssertNotEqual(lowFork.nextTarget, lowFork.target, "the schedule retargets")
        XCTAssertEqual(full.canonicalTip, try hash(line[6]))

        for rootHeight in 1...3 as ClosedRange<UInt64> {
            let message = "settled at \(rootHeight)"
            let root = try hash(line[Int(rootHeight)])
            let summary = try XCTUnwrap(full.settledSummary(at: root), message)
            var settled = try ChainTree.restore(
                settledAt: summary,
                replaying: batches.filter { $0.height >= rootHeight }.map(\.batch),
                context: context, specs: [spec]
            )
            var reference = full.detached()
            XCTAssertEqual(settled.canonicalTip, reference.canonicalTip, message)
            XCTAssertEqual(settled.heaviestExecutedTip(), reference.heaviestExecutedTip(), message)
            for block in line.dropFirst(Int(rootHeight)) {
                XCTAssertEqual(view(settled, try hash(block)), view(reference, try hash(block)), message)
            }

            // New headers on the line and on a fork above the settled block,
            // weighed and executed on both trees.
            var tip = line.last!
            var fresh: [Block] = []
            for index in 0..<3 {
                tip = try await next(tip, nonce: 1_000 * rootHeight + UInt64(index))
                fresh.append(tip)
            }
            fresh.append(try await next(line[Int(rootHeight)], nonce: 2_000 * rootHeight))
            fresh.append(try await next(fresh.last!, nonce: 3_000 * rootHeight))
            for block in fresh {
                XCTAssertEqual(try outcome(try weigh(block, into: &settled)), try outcome(try weigh(block, into: &reference)), message)
            }
            for block in fresh {
                let blockHash = try hash(block)
                let actual = try outcome(try await TreeDriver.connect(blockHash, on: &settled, fetcher: fetcher))
                let expected = try outcome(try await TreeDriver.connect(blockHash, on: &reference, fetcher: fetcher))
                XCTAssertEqual(actual, expected, "\(message): execute \(block.height)")
                XCTAssertTrue(settled.isExecuted(blockHash: blockHash), message)
            }
            XCTAssertEqual(settled.canonicalTip, reference.canonicalTip, message)
            XCTAssertEqual(settled.heaviestExecutedTip(), reference.heaviestExecutedTip(), message)
            for block in line.dropFirst(Int(rootHeight)) + fresh {
                XCTAssertEqual(view(settled, try hash(block)), view(reference, try hash(block)), message)
            }
            for height in 0...reference.getHighestBlockHeight() {
                XCTAssertEqual(
                    settled.canonicalBlockHash(atHeight: height),
                    height >= rootHeight ? reference.canonicalBlockHash(atHeight: height) : nil, message
                )
            }

            // Below the settled block: a sibling of it, a block on a branch
            // leaving its line below it, and a genesis are declined, never held
            // to retry; the full tree weighs the first two.
            let sibling = try await next(line[Int(rootHeight) - 1], nonce: 4_000 * rootHeight)
            let siblingChild = try await next(sibling, nonce: 5_000 * rootHeight)
            for block in [sibling, siblingChild] {
                XCTAssertEqual(try weigh(block, into: &settled).failure, .belowSettledRoot, message)
                XCTAssertNotNil(try weigh(block, into: &reference).update, message)
            }
            XCTAssertEqual(try weigh(siblingChild, into: &settled).failure, .belowSettledRoot,
                           "\(message): its parent is not held, but it is still declined")
            if rootHeight > 1 {
                XCTAssertEqual(try weigh(line[Int(rootHeight) - 1], into: &settled).failure, .belowSettledRoot, message)
            }
            XCTAssertEqual(settled.insertGenesis(genesis, spec: spec, childIndex: testChildIndex(genesis)).failure,
                           .belowSettledRoot, message)
            // A header above the settled block whose parent is simply not yet
            // held is still held to retry.
            let unknownParent = try await next(try await next(tip, nonce: 6_000 * rootHeight), nonce: 7_000 * rootHeight)
            XCTAssertEqual(try weigh(unknownParent, into: &settled).failure, .unavailableEvidence, message)
        }
    }
}
