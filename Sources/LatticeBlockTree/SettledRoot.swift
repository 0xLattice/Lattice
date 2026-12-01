import UInt256
import LatticePrimitives
import LatticePoW

/// What a tree started at a settled block needs of the history below it.
///
/// A node may settle a block (node-local finality): it declines every header
/// and work fact below it, so nothing below it can be extended or weighed
/// again. A tree restored from this summary and the batches for the blocks at
/// or above the settled block (`ChainTree.restore(settledAt:replaying:)`)
/// answers for those blocks exactly as the tree it was taken from
/// (`ChainTree.settledSummary(at:)`), and declines what lies below. Lattice's
/// rules and consensus bytes are unchanged: this is a node's choice of what
/// to keep, never a protocol fact.
public struct SettledRoot: Codable, Sendable, Equatable {
    /// The settled block. Executed from genesis in the tree it was taken
    /// from, so the restored tree holds it executed.
    public let blockHash: String
    /// The parent it names, which the restored tree never holds.
    public let parentBlockHash: String
    public let blockHeight: UInt64
    /// The difficulty anchor its descendants' schedule is measured against
    /// (the height-1 block's timestamp and target, §5.1); absent when the
    /// settled block is at height 1 and is its own anchor.
    public let anchorTimestamp: Int64?
    public let anchorTarget: String?
    /// The credited work of its ancestors: what `getCumulativeWork` adds
    /// below it.
    public let ancestryWork: WorkSum
    /// The child directories whose runs (§9.10) the tree served when the
    /// summary was taken: a restored tree answers runs exactly for these.
    public let servedDirectories: [String]
    /// Per served directory, the run its parent's nearest committer keeps,
    /// when one is below the settled block.
    public let carriers: [String: SettledCarrier]
    /// Per served directory, committers below the settled block whose runs
    /// no longer grow, kept so a child's derivation (`applyParentRun`)
    /// still credits the child blocks they commit: those the producer chose
    /// to retain (`settledSummary(at:retainingRuns:)`).
    public let retainedRuns: [String: [SettledCarrier]]

    public init(
        blockHash: String,
        parentBlockHash: String,
        blockHeight: UInt64,
        anchorTimestamp: Int64?,
        anchorTarget: String?,
        ancestryWork: WorkSum,
        servedDirectories: [String],
        carriers: [String: SettledCarrier],
        retainedRuns: [String: [SettledCarrier]] = [:]
    ) {
        self.blockHash = blockHash
        self.parentBlockHash = parentBlockHash
        self.blockHeight = blockHeight
        self.anchorTimestamp = anchorTimestamp
        self.anchorTarget = anchorTarget
        self.ancestryWork = ancestryWork
        self.servedDirectories = servedDirectories
        self.carriers = carriers
        self.retainedRuns = retainedRuns
    }
}

/// A committer below the settled block and its run (§9.10) into one
/// directory: what run attribution and a child's derivation
/// (`applyParentRun`) read of it. The nearest committer of the settled
/// block's parent, whose run still grows, or a retained one whose run no
/// longer does.
public struct SettledCarrier: Codable, Sendable, Equatable {
    public let blockHash: String
    /// The child block it commits into the directory.
    public let committedChild: String
    /// The state it was applied to: a child block takes its run only when
    /// anchored there. Absent when its header was not recorded.
    public let prevStateCID: String?
    /// The credited work of its own grinds.
    public let grindWork: WorkSum
    /// Its run over the blocks below the settled block; the blocks at or
    /// above it are credited again as they replay.
    public let runBelow: WorkSum

    public init(
        blockHash: String,
        committedChild: String,
        prevStateCID: String?,
        grindWork: WorkSum,
        runBelow: WorkSum
    ) {
        self.blockHash = blockHash
        self.committedChild = committedChild
        self.prevStateCID = prevStateCID
        self.grindWork = grindWork
        self.runBelow = runBelow
    }
}

/// A `SettledRoot` as the graph holds it, by handle.
struct SettledBase: Sendable {
    struct Run: Sendable {
        let carrier: UInt32
        let below: WorkSum
    }

    struct Carrier: Sendable {
        let prevState: StateID?
        let grindWork: WorkSum
        var children: [String: BlockID]
    }

    let summary: SettledRoot
    /// The settled block's parent, interned and never held.
    let parent: UInt32
    let anchor: DifficultyAnchor?
    let runs: [String: Run]
    /// Per directory, the retained committers' runs.
    let retained: [String: [Run]]
    /// Each carrier, interned and never held, with the header fields read
    /// of it.
    let carriers: [UInt32: Carrier]

    var height: UInt64 { summary.blockHeight }
}

extension BlockGraph {
    /// Start an empty graph at `root`: its block and parent named, its
    /// carriers interned. False when the summary names anything that is not
    /// a standard CID, or is not internally consistent.
    func startSettled(at root: SettledRoot) -> Bool {
        guard roots.isEmpty, settledRoot == Self.none, root.blockHeight > 0,
              let id = BlockID(root.blockHash), let parentID = BlockID(root.parentBlockHash),
              id != parentID else { return false }
        let anchor: DifficultyAnchor?
        if root.blockHeight == 1 {
            guard root.anchorTimestamp == nil, root.anchorTarget == nil else { return false }
            anchor = nil
        } else {
            guard let timestamp = root.anchorTimestamp,
                  let target = root.anchorTarget.flatMap(UInt256.fromHexDigits), target > .zero
            else { return false }
            anchor = DifficultyAnchor(blockHeight: 1, timestamp: timestamp, target: target)
        }
        let served = Set(root.servedDirectories)
        guard served.count == root.servedDirectories.count,
              root.carriers.keys.allSatisfy(served.contains),
              root.retainedRuns.keys.allSatisfy(served.contains) else { return false }
        let block = intern(id)
        let parent = intern(parentID)
        var carriers: [UInt32: SettledBase.Carrier] = [:]
        /// Intern one committer, merging what several directories say of it.
        func hold(_ carrier: SettledCarrier, directory: String) -> SettledBase.Run? {
            guard let carrierID = BlockID(carrier.blockHash), carrierID != id,
                  let child = BlockID(carrier.committedChild) else { return nil }
            let prevState: StateID?
            if let cid = carrier.prevStateCID {
                guard let state = StateID(cid) else { return nil }
                prevState = state
            } else {
                prevState = nil
            }
            let handle = intern(carrierID)
            if let held = carriers[handle] {
                // One block commits one child per directory.
                guard held.prevState == prevState, held.grindWork == carrier.grindWork,
                      held.children[directory].map({ $0 == child }) ?? true else { return nil }
                carriers[handle]!.children[directory] = child
            } else {
                carriers[handle] = SettledBase.Carrier(
                    prevState: prevState, grindWork: carrier.grindWork, children: [directory: child]
                )
            }
            return SettledBase.Run(carrier: handle, below: carrier.runBelow)
        }
        var runs: [String: SettledBase.Run] = [:]
        for (directory, carrier) in root.carriers {
            guard let run = hold(carrier, directory: directory) else { return false }
            runs[directory] = run
        }
        var retained: [String: [SettledBase.Run]] = [:]
        for (directory, committers) in root.retainedRuns {
            for committer in committers {
                guard let run = hold(committer, directory: directory),
                      run.carrier != runs[directory]?.carrier,
                      !(retained[directory] ?? []).contains(where: { $0.carrier == run.carrier })
                else { return false }
                retained[directory, default: []].append(run)
            }
        }
        settledRoot = block
        settled = SettledBase(
            summary: root, parent: parent, anchor: anchor,
            runs: runs, retained: retained, carriers: carriers
        )
        return true
    }

    /// The child `committer` commits into `directory`: its recorded
    /// commitment, or, for a carrier below the settled root, the summary's.
    func carriedChild(of committer: UInt32, directory: String) -> BlockID? {
        committedChild(of: committer, directory: directory)
            ?? settled?.carriers[committer]?.children[directory]
    }

    /// The state `committer` was applied to, recorded or carried.
    func carriedPrevState(of committer: UInt32) -> StateID? {
        prevStateID(of: committer) ?? settled?.carriers[committer]?.prevState
    }

    /// The credited work of `committer`'s own grinds, held or carried.
    func carriedGrindWork(of committer: UInt32) -> WorkSum {
        settled?.carriers[committer]?.grindWork ?? grindWork(of: committer)
    }
}

extension ChainTree {
    /// The settled block this tree starts at, when it was restored from a
    /// `SettledRoot`; nil for a tree that starts at genesis.
    public var settledRootHash: String? {
        graph.settled.map { $0.summary.blockHash }
    }

    /// The settled block's height: every header at or below it, other than
    /// the settled block itself, is declined.
    package var settledHeight: UInt64? {
        graph.settled?.height
    }

    /// The summary a tree started at `blockHash` restores from, taken from
    /// this tree: from a tree started at genesis, or at a lower settled
    /// block (a compaction). Nil unless `blockHash` is held above height 0
    /// and executed from this tree's root — a block not yet executed cannot
    /// be settled — and declares its root's spec.
    ///
    /// The runs it carries are those of the directories this tree serves
    /// (`serveRuns(for:)`): the run each directory's committer nearest
    /// below `blockHash` keeps, which still grows, and the run of every
    /// other committer below it whose committed child `retainingRuns`
    /// accepts — so a child level restored from the settled tree still
    /// credits that child (`applyParentRun`). A committer below
    /// `blockHash` not retained is not credited again by a tree restored
    /// from the summary. O(blocks this tree holds).
    public func settledSummary(
        at blockHash: String,
        retainingRuns: (_ directory: String, _ committedChild: String) -> Bool = { _, _ in false }
    ) -> SettledRoot? {
        let graph = self.graph
        guard let block = graph.handle(blockHash), graph.isAnchored(block),
              graph[block].height > 0, graph[block].parent != BlockGraph.none,
              graph.rootSpec(of: block) == graph[block].spec,
              let cumulative = getCumulativeWork(forHash: blockHash),
              let ancestryWork = cumulative.subtracting(graph.work(of: block)) else { return nil }
        let height = graph[block].height
        let anchor: DifficultyAnchor?
        if height == 1 {
            anchor = nil
        } else {
            guard let inherited = difficultyAnchor(forBlockHash: blockHash) else { return nil }
            anchor = inherited
        }
        let parent = graph[block].parent
        func summarized(_ committer: UInt32, child: String, below: WorkSum) -> SettledCarrier {
            SettledCarrier(
                blockHash: graph.hash(committer),
                committedChild: child,
                prevStateCID: graph.carriedPrevState(of: committer)?.string,
                grindWork: graph.carriedGrindWork(of: committer),
                runBelow: below
            )
        }
        var carriers: [String: SettledCarrier] = [:]
        var retained: [String: [SettledCarrier]] = [:]
        if !graph.served.isEmpty {
            let subtree = graph.subtree(of: block)
            let above = Set(subtree)
            for directory in graph.served {
                let carrier = graph.carrier(of: parent, directory: directory)
                if carrier != BlockGraph.none,
                   let child = graph.carriedChild(of: carrier, directory: directory),
                   let run = graph.runWork[directory]?[carrier] {
                    // The blocks at or above the settled block that are in
                    // this run are credited to it again as they replay.
                    var again = WorkTotal()
                    for member in subtree where graph.carrier(of: member, directory: directory) == carrier {
                        graph.addDirectWork(of: member, to: &again)
                    }
                    guard let below = run.subtracting(again.exact) else { return nil }
                    carriers[directory] = summarized(carrier, child: child.string, below: below)
                }
                for (child, committers) in graph.committers[directory] ?? [:] where retainingRuns(directory, child) {
                    for committer in committers where committer != carrier && !above.contains(committer) {
                        guard let run = graph.runWork[directory]?[committer] else { continue }
                        retained[directory, default: []].append(summarized(committer, child: child, below: run))
                    }
                }
                retained[directory]?.sort { $0.blockHash < $1.blockHash }
            }
        }
        return SettledRoot(
            blockHash: blockHash,
            parentBlockHash: graph.hash(parent),
            blockHeight: height,
            anchorTimestamp: anchor?.timestamp,
            anchorTarget: anchor.map { $0.target.toHexString() },
            ancestryWork: ancestryWork,
            servedDirectories: graph.served.sorted(),
            carriers: carriers,
            retainedRuns: retained
        )
    }

    /// Rebuild a tree that starts at a settled block rather than at genesis:
    /// from `root` (`settledSummary(at:)` of the tree it replaces) and the
    /// batches of the blocks at or above it, the settled block's own among
    /// them, in any order. The settled block is held executed; every block
    /// fact below it, or on a branch that leaves the settled block's line
    /// below it, is skipped, and so is a work, validation or exclusion fact
    /// for a block the tree does not hold. Otherwise as
    /// `restore(replaying:context:specs:parent:)`; `specs` must hold the
    /// settled block's spec for headers above it to be admitted.
    ///
    /// The tree answers for blocks at or above the settled block exactly as
    /// the tree the summary was taken from; heights below it answer nil.
    /// Serve the summary's directories (`serveRuns(for:)`) as after any
    /// restore.
    public static func restore(
        settledAt root: SettledRoot,
        replaying batches: [BlockImportBatch],
        context: ChainRuntimeContext,
        specs: [ChainSpec] = [],
        parent: ChainTree? = nil
    ) throws -> ChainTree {
        try restoring(batches, context: context, specs: specs, parent: parent, settled: root)
    }

    /// `restore(settledAt:replaying:)` from facts kept once each, as
    /// `restore(facts:)`.
    public static func restore(
        settledAt root: SettledRoot,
        facts: [ChainFact],
        context: ChainRuntimeContext,
        specs: [ChainSpec] = [],
        parent: ChainTree? = nil
    ) throws -> ChainTree {
        try restoring(replayBatches(of: facts), context: context, specs: specs, parent: parent, settled: root)
    }
}
