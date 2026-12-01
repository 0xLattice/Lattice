import LatticePrimitives
import LatticePoW

/// The reads and the one write the admission tier (`LatticeImport`) needs
/// from a `ChainTree`. Every one is a view onto the existing value structs.
extension ChainTree {
    /// Whether some block of this chain's executed set produced `stateCID`:
    /// a block on ANY branch, executed from genesis and not under an excluded
    /// root, whose post-state is `stateCID`. This is what a child's
    /// `parentState` must be (parent-chain continuity), and it is not a tip
    /// question: a side branch this chain executed counts the same.
    public func executedSetProduced(stateCID: String) -> Bool {
        guard let canonical = CIDIdentity.canonicalString(stateCID) else { return false }
        if let state = graph.stateHandle(canonical), graph.chainProduced(state) { return true }
        return settledHeights(of: canonical) != nil
    }

    /// Whether this chain's executed set carried its state forward from
    /// `fromStateCID` to `toStateCID` (§5.3 step 6): some block of the
    /// executed set produced `toStateCID`, and is or descends from a block
    /// that produced `fromStateCID`. From the genesis pre-state, or between
    /// equal states, it is `executedSetProduced(toStateCID)`: equality is never
    /// evidence on its own, so a forged state cannot be carried along by
    /// matching an unproven one. Logarithmic in the parent's size whatever the
    /// distance between the two states, and near-linear in how many blocks
    /// produced each, so many blocks sharing a state cannot make it quadratic.
    ///
    /// On a tree started at a settled block, a state produced below it is
    /// read from `settledStateHeights`: every block the tree holds descends
    /// from that block's ancestry, and on the ancestry a producer of `from`
    /// is an ancestor of a producer of `to` exactly when it is no higher.
    public func executedSetAdvanced(from fromStateCID: String, to toStateCID: String) -> Bool {
        guard let from = CIDIdentity.canonicalString(fromStateCID),
              let to = CIDIdentity.canonicalString(toStateCID) else {
            return false
        }
        if from == to || from == LatticeState.emptyHeader.rawCID {
            return executedSetProduced(stateCID: to)
        }
        let fromProducers = graph.stateHandle(from).map(graph.anchoredProducers(of:)) ?? []
        let toProducers = graph.stateHandle(to).map(graph.anchoredProducers(of:)) ?? []
        if graph.weights.anyEncloses(fromProducers, toProducers) { return true }
        guard let below = settledHeights(of: from) else { return false }
        if !toProducers.isEmpty { return true }
        return settledHeights(of: to).map { below.lowerBound <= $0.upperBound } ?? false
    }

    /// Where on the settled block's ancestry `stateCID` was produced, for a
    /// tree started at one.
    private func settledHeights(of stateCID: String) -> ClosedRange<UInt64>? {
        guard graph.settled != nil, let settledStateHeights else { return nil }
        return settledStateHeights(stateCID)
    }

    /// This chain's genesis roots: the children of the genesis fork, which
    /// the act-on descent takes like any other fork (`heaviestExecutedTip`).
    /// A tree started at a settled block has that block as its one root.
    public var genesisRoots: [String] {
        graph.roots.map(graph.hash)
    }

    /// Whether `blockHash` is a proven-invalid subtree root. Its work still
    /// weighs; the fork-choice descent never steps into it.
    public func isExcludedRoot(_ blockHash: String) -> Bool {
        graph.handle(blockHash).map(graph.isExcludedRoot) ?? false
    }

    /// Whether this chain executed `blockHash`'s transition and found it
    /// valid. Irrevocable: execution is a fact about immutable bytes, so an
    /// executed block is never later proven invalid (`applyConnect`).
    public func isExecuted(blockHash: String) -> Bool {
        graph.handle(blockHash).map(graph.isValidated) ?? false
    }

    /// The recorded header fields of a held block (post/prev state, spec,
    /// target, next target, height, timestamp): what header linkage reads for
    /// a parent.
    public func headerSnapshot(of blockHash: String) -> TipBlockSnapshot? {
        graph.handle(blockHash).flatMap(graph.snapshot(of:))
    }

    /// The parent-chain state a held block anchors to (its header's
    /// `parentState`): `headerSnapshot(of:)`'s `parentStateCID`, without
    /// spelling the snapshot's other states.
    public func parentStateCID(of blockHash: String) -> String? {
        graph.handle(blockHash).flatMap(graph.parentStateID(of:))?.string
    }

    /// The parent CID a held block names, held or not.
    package func parentHash(of blockHash: String) -> String? {
        parent(of: blockHash)
    }

    /// Whether the grind `id` may be credited at `blockHash`: a grind has one
    /// location in a chain.
    package func acceptsWorkLocation(of id: String, at blockHash: String) -> Bool {
        graph.grindHandle(id).map { graph.hash(graph.grinds[Int($0)].block) == blockHash } ?? true
    }

    /// The block's strongest own grind (ties to the smaller ID) — never an
    /// attributed run.
    package func strongestGrind(of blockHash: String) -> VerifiedWorkContribution? {
        guard let block = graph.handle(blockHash) else { return nil }
        return graph.grinds(at: block)
            .filter { !graph.grinds[Int($0)].isAttributed }
            .compactMap(graph.contribution)
            .max {
                $0.work != $1.work ? $0.work < $1.work : $0.id > $1.id
            }
    }

    /// Apply one locally authenticated admission batch through the single
    /// fact reducer that live admission and replay share.
    package mutating func apply(_ batch: BlockImportBatch) throws -> SubmissionResult? {
        try applyStaged(batch)
    }
}
