import Foundation
import cashew
import LatticePrimitives
import LatticePoW
import LatticeValidation
import LatticeProofs
import LatticeBlockTree

// MARK: - Parent-chain facts

/// What a child chain's execution asks of its parent chain: continuity,
/// about the parent's EXECUTED SET — every block executed from genesis on any
/// branch, minus excluded subtrees — never about its tip, and for the parent
/// chain the link names.
public protocol ParentChainFacts: Sendable {
    /// Whether the parent's executed set, on any branch, carried its state
    /// forward from `link.fromStateCID` to `link.toStateCID`: some block of it
    /// produced `toStateCID` and is or descends from one that produced
    /// `fromStateCID` (from the parent's genesis pre-state, or between equal
    /// states, only that `toStateCID` was produced).
    ///
    /// Async so a source that cannot lend the parent's tree to a connect
    /// (one that keeps mutating it elsewhere) answers the exact link asked
    /// from its live executed set. False means only "not yet": the block
    /// awaits the fact, never invalid on it.
    func hasContinuity(_ link: ParentStateContinuityLink) async -> Bool
}

/// A parent level's facts as values: its tree, whose executed set and path
/// answer continuity.
public struct ParentLevelFacts: ParentChainFacts {
    public var tree: ChainTree
    /// The parent chain's path: facts answer only for links naming it.
    public let path: [String]?

    /// `path` defaults to the tree's own context.
    public init(tree: ChainTree, path: [String]? = nil) {
        self.tree = tree
        self.path = path ?? tree.context?.path
    }

    public func hasContinuity(_ link: ParentStateContinuityLink) -> Bool {
        link.parentPath == path
            && tree.executedSetAdvanced(from: link.fromStateCID, to: link.toStateCID)
    }
}

/// One parent fact a child's execution needs, and how a source answers it.
enum ParentFactQuery: Sendable {
    case continuity(ParentStateContinuityLink)
    /// The block commits no parent state: no fact may be offered for it.
    case none
}

enum ParentFactAnswer: Sendable, Equatable {
    case present
    case absent
    case malformed
}

typealias ParentFactLookup = @Sendable (ParentFactQuery) async -> ParentFactAnswer

// MARK: - Results

/// What one admission operation applied to a `ChainTree`.
public struct ChainTreeUpdate: Sendable {
    /// The block the batches are about.
    public let blockHash: String
    /// The batches the tree applied, in order. The caller MUST persist all of
    /// them in one transaction — a restart must see both or neither;
    /// `ChainTree.restore` rebuilds the tree from them in any order. One
    /// batch, except a header that lands excluded: its block and work, then
    /// its exclusion (a batch carries at most one exclusion and nothing
    /// beside it).
    public let batches: [BlockImportBatch]
    /// Whether this operation excluded the block: a header admitted with its
    /// work but failing a validity rule (§9.9), or an execution that proved
    /// it invalid. Its work still weighs; it is never selected.
    public let excluded: Bool
    /// The canonical change, when the projection moved.
    public let commit: ChainCommit?
    /// The executed post-state (`applyConnect` of a valid block only).
    public let materializedPostState: LatticeState?
    /// The state diff of the block this update executed (`applyConnect` of
    /// a valid block only); nil when nothing was executed. An execution
    /// output for the node's state window, not a consensus fact.
    public let stateDiff: StateDiff?
    /// Every block whose credited work these batches added or raised, plus
    /// every block they connected — a grafted orphan component in full
    /// (`SubmissionResult.weighed`). What a child's derivation of this
    /// level's runs needs, forwarded unchanged (`applyParentRun`).
    public let weighed: [String]
}

public enum ChainTreeAdmission: Sendable {
    case applied(ChainTreeUpdate)
    /// Nothing new: no fact was emitted, and the projection, always current,
    /// did not move, so `promotedCommit` is nil. (Re-connecting an executed block is not this: it
    /// re-emits its validation batch, as the actor path re-stages it, and
    /// replaying that batch is a no-op.)
    case duplicate(promotedCommit: ChainCommit?)
    /// Refused: no fact was emitted and the tree is unchanged. For a header,
    /// only `.proofOfWorkInvalid` blames its sender; `.notYetValid` and
    /// `.unavailableEvidence` are held and retried; anything else is dropped,
    /// `.belowSettledRoot` included.
    case rejected(BlockImportError)

    public var update: ChainTreeUpdate? {
        if case .applied(let update) = self { return update }
        return nil
    }

    public var failure: BlockImportError? {
        if case .rejected(let failure) = self { return failure }
        return nil
    }
}

/// The inputs of one execution, captured from the tree so the execution can
/// run off it: the block, the chain it is on, the grind its batch re-states,
/// the commitments already recorded, and the parent's difficulty anchor.
public struct ConnectJob: Sendable {
    public let blockHash: String
    public let context: ChainRuntimeContext
    let contribution: VerifiedWorkContribution
    let recordedChildCommitments: [String: String]?
    let anchors: AnchorSnapshot
}

/// The difficulty anchors a job captured. Asked for anything else it has
/// none, which validation reports as `AnchorUnavailable`.
struct AnchorSnapshot: DifficultyAnchorSource {
    let anchors: [String: DifficultyAnchor]

    func difficultyAnchor(forBlockHash hash: String) async -> DifficultyAnchor? {
        anchors[hash]
    }
}

/// The result of `ChainTree.connect`: a verdict to apply with
/// `applyConnect`, or a non-verdict to retry.
public struct ConnectVerdict: Sendable {
    enum Outcome: Sendable {
        /// Executed and valid, with the block `connect` decoded to execute it.
        case valid(BlockImportBatch, LatticeState?, StateDiff, Block)
        /// Execution completed and proved the block invalid.
        case invalid(isGenesis: Bool)
        /// No verdict (availability, ordering, missing parent facts).
        case retry(BlockImportError)
    }

    public let blockHash: String
    let outcome: Outcome

    /// Whether execution completed and proved the block invalid.
    public var provesInvalid: Bool {
        if case .invalid = outcome { return true }
        return false
    }

    /// The non-verdict failure, when execution could not decide.
    public var retryFailure: BlockImportError? {
        if case .retry(let failure) = outcome { return failure }
        return nil
    }

    /// The post-state the block's execution produced, when the verdict is
    /// valid (`ChainTreeUpdate.materializedPostState` once applied). Nil for
    /// any other verdict; a valid execution always materializes one.
    ///
    /// It is the transition's sparse state: the nodes the execution created,
    /// over the pre-state it read. A caller that executes the block's child
    /// before this verdict is applied and its state stored must serve those
    /// nodes to the child's execution itself (its fetcher resolves the
    /// child's `prevState` by CID). One that finds none commits before it
    /// executes the child.
    public var materializedPostState: LatticeState? {
        if case .valid(_, let state, _, _) = outcome { return state }
        return nil
    }

    /// The state diff the block's execution produced, when the verdict is
    /// valid (`ChainTreeUpdate.stateDiff` once applied): node bookkeeping
    /// for its state window, not a consensus fact. Nil for any other
    /// verdict.
    public var stateDiff: StateDiff? {
        if case .valid(_, _, let diff, _) = outcome { return diff }
        return nil
    }

    /// The block `connect` executed, as it decoded it, when the verdict is
    /// valid: a caller storing the block need not resolve and decode its
    /// node again. Its own node, and its spec when connect had its parent's
    /// verdict: its other links (parent, transactions, states, children) are
    /// not loaded. Nil for any other verdict.
    public var connectedBlock: Block? {
        if case .valid(_, _, _, let block) = outcome { return block }
        return nil
    }
}

/// A chain bootstrapped from its genesis, with the one batch that seeds it:
/// the genesis's block, its work and its validation.
public struct GenesisBootstrap: Sendable {
    public let tree: ChainTree
    public let facts: BlockImportBatch
    public let stateDiff: StateDiff
    public let materializedPostState: LatticeState?
}

// MARK: - Operations

extension ChainTree {
    /// A root block's own grind — its proof-of-work against its own target —
    /// or nil when the hash misses it. A child block's grind comes from
    /// `ChildBlockProof.verifySecuringWork` instead.
    public static func rootWork(of block: Block) -> VerifiedWorkContribution? {
        guard let blockHash = try? BlockHeader(node: block).rawCID else { return nil }
        return BlockImport.rootWork(of: block, blockHash: blockHash)
    }

    /// Weigh one block of a ROOT chain from its header, credited with its
    /// own proof-of-work (`rootWork`): its hash meets its own target. See
    /// `insertHeader`.
    public mutating func insertRootHeader(
        _ block: Block,
        childIndex: FlatDictionary<BlockHeader>,
        validationContext: ValidationContext = .current
    ) -> ChainTreeAdmission {
        guard let context else { return .rejected(.notAcceptedAtCurrentChain) }
        guard let blockHash = try? BlockHeader(node: block).rawCID else {
            return .rejected(.proofOfWorkInvalid)
        }
        guard context.isRoot else {
            return .rejected(.crossChainEvidenceRequired(.childProof(
                chainPath: context.path, childCID: blockHash
            )))
        }
        guard let work = BlockImport.rootWork(of: block, blockHash: blockHash) else {
            return .rejected(.proofOfWorkInvalid)
        }
        return insertHeader(
            block, blockHash: blockHash, childIndex: childIndex,
            work: work, validationContext: validationContext
        )
    }

    /// Weigh one block of a CHILD chain from its header, credited with the
    /// work of a verified child proof of exactly this block
    /// (`ChildBlockProof.verifySecuringWork` for this chain's path). See
    /// `insertHeader`. The proof is verified by the caller, and its failures
    /// classify by `headerFailure`. Evidence whose
    /// grind misses the child's own target yields no contribution: a
    /// proof-of-work failure here.
    public mutating func insertChildHeader(
        _ block: Block,
        childIndex: FlatDictionary<BlockHeader>,
        evidence: VerifiedChildEvidence,
        validationContext: ValidationContext = .current
    ) -> ChainTreeAdmission {
        guard let context else { return .rejected(.notAcceptedAtCurrentChain) }
        guard !context.isRoot else { return .rejected(.protocolInvalid) }
        guard let blockHash = try? BlockHeader(node: block).rawCID,
              CIDIdentity.canonicalString(evidence.childCID) == blockHash,
              let work = evidence.contribution else {
            return .rejected(.proofOfWorkInvalid)
        }
        return insertHeader(
            block, blockHash: blockHash, childIndex: childIndex,
            work: work, validationContext: validationContext
        )
    }

    /// How header admission treats a failed `verifySecuringWork`: bytes that
    /// do not match their CID are a proof-of-work failure (blame); a carrier
    /// whose bytes match but are not a well-formed block (a non-standard
    /// link included), or a child `parentState` that is not its carrier's
    /// `prevState`, is structural (drop, no blame; spec §9.9).
    package static func headerFailure(
        _ failure: ChildProofVerificationFailure
    ) -> BlockImportError {
        switch failure {
        case .malformedEvidence: .proofOfWorkInvalid
        case .protocolInvalid: .protocolInvalid
        case .crossChainEvidenceRequired(let requirement):
            .crossChainEvidenceRequired(requirement)
        }
    }

    /// Weigh one block from its header, synchronously (§9.9 header
    /// admission). `childIndex` is the block's own (bound by CID): run
    /// attribution reads what it does NOT commit. `work` is its verified
    /// grind. Linkage reads the parent from this tree — excluded or not — and
    /// the target schedule from its root's spec. A block already held takes
    /// `addWork`.
    ///
    /// - Weighed: the block fact (declared post-state, child commitments)
    ///   and its work fact.
    /// - Weighed and excluded: the same, then its exclusion — for
    ///   `spec != parent.spec` or `prevState != parent.postState`. Its work
    ///   weighs; it is never selected.
    /// - `.proofOfWorkInvalid` (blame): no work, or off the schedule
    ///   (`timestamp <= parent.timestamp`, or the target).
    /// - `.notYetValid` / `.unavailableEvidence` (hold): a timestamp in this
    ///   node's future, an unknown parent, or a difficulty anchor not in hand.
    /// - `.belowSettledRoot` (drop, no blame): on a tree started at a settled
    ///   block, a block at or below its height, or one above it whose parent
    ///   at its height is not the settled block — a branch leaving the
    ///   settled block's line below it.
    /// - Anything else (drop, no blame): version, height, the child-index
    ///   binding or a non-standard child in it, a malformed reward
    ///   recipient, a genesis.
    ///
    /// No validation and no cross-chain fact: a weighed-only block issues
    /// none. Internal so a test can admit under a hash and grind of its own;
    /// a node enters through `insertRootHeader`/`insertChildHeader`.
    mutating func insertHeader(
        _ block: Block,
        blockHash: String,
        childIndex: FlatDictionary<BlockHeader>,
        work contribution: VerifiedWorkContribution,
        validationContext: ValidationContext
    ) -> ChainTreeAdmission {
        guard contribution.work > .zero else {
            return .rejected(.proofOfWorkInvalid)
        }
        guard block.hasWellFormedRewardRecipient else {
            return .rejected(.protocolInvalid)
        }
        if contains(blockHash: blockHash) {
            return addWork(contribution, to: blockHash)
        }
        if let settledHeight,
           block.height <= settledHeight
            || (block.height == settledHeight + 1
                && !(block.parent.map { contains(blockHash: $0.rawCID) } ?? false)) {
            return .rejected(.belowSettledRoot)
        }
        guard acceptsWorkLocation(of: contribution.id, at: blockHash) else {
            return .rejected(.providerMalformedEvidence)
        }
        // A genesis is never weighed from a header: only `insertGenesis`
        // admits a root.
        guard let parentHash = block.parent?.rawCID else {
            return .rejected(.protocolInvalid)
        }
        guard let parent = headerSnapshot(of: parentHash) else {
            return .rejected(.unavailableEvidence)
        }
        // The schedule is the root's spec's, whatever the parent declares.
        guard let spec = scheduleSpec(underParent: parentHash) else {
            return .rejected(.notAcceptedAtCurrentChain)
        }
        guard childIndex.isWellFormed,
              (try? HeaderImpl(node: childIndex).rawCID)
                == block.children.rawCID else {
            return .rejected(.protocolInvalid)
        }
        let admission: HeaderAdmission
        do {
            admission = try block.headerAdmission(
                parent: HeaderLinkageParent(
                    height: parent.tipHeight,
                    timestamp: parent.timestamp,
                    target: parent.target,
                    nextTarget: parent.nextTarget,
                    postStateCID: parent.postStateCID,
                    specCID: parent.specCID
                ),
                spec: spec,
                inheritedAnchor: { difficultyAnchor(forBlockHash: parentHash) },
                validationContext: validationContext
            )
        } catch {
            return .rejected(classifyValidationFailure(error))
        }
        let weighed = BlockImport.admissionFacts(
            blockHash: blockHash,
            block: block,
            contribution: contribution,
            kind: .block(nil, validated: false),
            childCommitments: childIndex.entries.mapValues(\.rawCID)
        )
        switch admission {
        case .malformed: return .rejected(.protocolInvalid)
        case .offSchedule: return .rejected(.proofOfWorkInvalid)
        case .linked: return applyAdmission([weighed], of: blockHash)
        case .excluded:
            return applyAdmission(
                [weighed, BlockImport.exclusionFacts(blockHash: blockHash)],
                of: blockHash,
                excluded: true
            )
        }
    }

    /// Credit another grind to a held block (the `.evidence` tier). A grind
    /// already credited at least as strongly is a duplicate; a grind located
    /// on another block is refused, since a grind has one location. Emits a
    /// work fact alone.
    public mutating func addWork(
        _ contribution: VerifiedWorkContribution,
        to blockHash: String
    ) -> ChainTreeAdmission {
        guard let hash = CIDIdentity.canonicalString(blockHash),
              contains(blockHash: hash) else {
            return .rejected(.unavailableEvidence)
        }
        guard contribution.work > .zero else {
            return .rejected(.notAcceptedAtCurrentChain)
        }
        if let existing = workContribution(id: contribution.id, at: hash),
           existing.work >= contribution.work {
            return .duplicate(promotedCommit: nil)
        }
        guard acceptsWorkLocation(of: contribution.id, at: hash) else {
            return .rejected(.providerMalformedEvidence)
        }
        return applyAdmission([BlockImportBatch.staged([
            .work(ChainWorkFact(blockHash: hash, contribution: contribution)),
        ])], of: hash)
    }

    /// Capture what executing a held block needs, so `connect` can run off
    /// the tree, on the tree's own chain. The validation batch re-states one
    /// grind the tree holds for the block: `grind` when named, else the
    /// strongest. Nil for a block this tree does not hold, a grind it does
    /// not hold there, or a tree made without a context.
    public mutating func connectJob(
        for blockHash: String,
        grind: String? = nil
    ) -> ConnectJob? {
        guard let context,
              let hash = CIDIdentity.canonicalString(blockHash),
              contains(blockHash: hash) else { return nil }
        let held = grind.map { workContribution(id: $0, at: hash) } ?? strongestGrind(of: hash)
        guard let contribution = held else { return nil }
        var anchors: [String: DifficultyAnchor] = [:]
        if let parentHash = parentHash(of: hash),
           let anchor = difficultyAnchor(forBlockHash: parentHash) {
            anchors[parentHash] = anchor
        }
        return ConnectJob(
            blockHash: hash,
            context: context,
            contribution: contribution,
            recordedChildCommitments: recordedChildCommitments(of: hash),
            anchors: AnchorSnapshot(anchors: anchors)
        )
    }

    /// Execute a job's block: the `.execution` tier's work, pure and off the
    /// tree. A child's parent facts are read from `parentFacts` (nil knows
    /// nothing, so a child block that needs one gets no verdict). Apply the
    /// result with `applyConnect`.
    ///
    /// `previous` is the verdict of the block executed just before this one,
    /// when blocks are executed in order: when it is valid and that block is
    /// this one's parent, validation reads the parent, and the spec they
    /// share, from it rather than fetching them again. The verdict is the one
    /// those fetches would give; where they would fail, the block gets that
    /// verdict instead of a retry.
    public static func connect(
        _ job: ConnectJob,
        after previous: ConnectVerdict? = nil,
        fetcher: any Fetcher,
        parentFacts: (any ParentChainFacts)? = nil,
        validationContext: ValidationContext = .current
    ) async -> ConnectVerdict {
        func verdict(_ outcome: ConnectVerdict.Outcome) -> ConnectVerdict {
            ConnectVerdict(blockHash: job.blockHash, outcome: outcome)
        }
        let context = job.context
        let resolvedHeader: BlockHeader
        let block: Block
        switch await BlockImport.resolveBlock(
            BlockHeader(rawCID: job.blockHash),
            fetcher: fetcher
        ) {
        case .success(let resolved):
            resolvedHeader = resolved.header
            block = resolved.block
        case .failure(let failure):
            return verdict(.retry(failure))
        }
        let isGenesis = block.parent == nil
        func rejected(_ failure: BlockImportError) -> ConnectVerdict {
            BlockImport.isDeterministicInvalidity(failure)
                ? verdict(.invalid(isGenesis: isGenesis))
                : verdict(.retry(failure))
        }
        if isGenesis {
            // A root chain executes only its configured genesis (§5.1).
            guard context.admitsGenesis(job.blockHash) else {
                return verdict(.retry(.protocolInvalid))
            }
            guard block.height == 0 else {
                return verdict(.invalid(isGenesis: true))
            }
        }
        // What validation reads by CID that is already in hand: the parent,
        // when `previous` executed it, and the spec, which every block of a
        // chain names (spec continuity), from that parent, or else read here
        // so the verdict hands it on. Each is attached only under the CID
        // this block links, so validation reads the bytes it would have
        // fetched. Without a parent in hand nothing is read here: validation
        // fetches the parent and spec together, as it always has. A spec this
        // read cannot get is left to validation, which reads it and
        // classifies the failure.
        let parent: VolumeImpl<Block>? = previous.flatMap { previous in
            guard let held = previous.connectedBlock, block.parent?.rawCID == previous.blockHash else { return nil }
            return VolumeImpl(rawCID: previous.blockHash, node: held)
        }
        var spec = block.spec
        if let parent {
            if let held = parent.node?.spec, held.node != nil, held.rawCID == spec.rawCID {
                spec = held
            } else if let read = try? await spec.resolve(fetcher: fetcher) {
                spec = read
            }
        }
        let executed = block.linking(parent: parent ?? block.parent, spec: spec)
        let transition: BlockImport.ExecutedTransition
        switch await BlockImport.executeTransition(
            block: executed,
            blockHash: job.blockHash,
            fetcher: fetcher,
            chain: job.anchors,
            parentFacts: context.isRoot
                ? nil : BlockImport.parentFactLookup(parentFacts),
            context: context,
            validationContext: validationContext
        ) {
        case .failure(let failure): return rejected(failure)
        case .success(let value): transition = value
        }
        let commitments: [String: String]
        if let recorded = job.recordedChildCommitments {
            commitments = recorded
        } else {
            switch await BlockImport.childCommitments(of: resolvedHeader, fetcher: fetcher) {
            case .success(let enumerated): commitments = enumerated
            case .failure(let failure): return rejected(failure)
            }
        }
        return verdict(.valid(
            BlockImport.admissionFacts(
                blockHash: job.blockHash,
                block: block,
                contribution: job.contribution,
                kind: .block(
                    transition.materializedPostState,
                    validated: true
                ),
                childCommitments: commitments
            ),
            transition.materializedPostState,
            transition.stateDiff,
            block.linking(parent: block.parent, spec: spec)
        ))
    }

    /// Apply a `connect` verdict. A valid block emits its validation batch
    /// and joins the executed set; a proven-invalid one emits its exclusion,
    /// its work still weighing. A root may be excluded only while another
    /// executed root stands; otherwise, like a block this tree no longer
    /// holds, the verdict is refused as `.notYetValid`. Execution and
    /// exclusion are never revoked: an invalid verdict for an executed block,
    /// or a valid one for an excluded block, contradicts a recorded fact and
    /// is refused as `.executedVerdictContradiction` — a local fault for the
    /// node to surface, never a fact.
    public mutating func applyConnect(_ verdict: ConnectVerdict) -> ChainTreeAdmission {
        let blockHash = verdict.blockHash
        switch verdict.outcome {
        case .retry(let failure):
            return .rejected(failure)
        case .invalid(let isGenesis):
            guard !isExecuted(blockHash: blockHash) else {
                return .rejected(.executedVerdictContradiction)
            }
            guard contains(blockHash: blockHash),
                  !isGenesis || hasExecutedRoot(besides: blockHash) else {
                return .rejected(.notYetValid)
            }
            return applyAdmission(
                [BlockImport.exclusionFacts(blockHash: blockHash)],
                of: blockHash,
                excluded: true
            )
        case .valid(let facts, let materializedPostState, let stateDiff, _):
            guard contains(blockHash: blockHash) else {
                return .rejected(.notYetValid)
            }
            // The reverse direction: a proven-invalid block is never executed.
            guard !isExcludedRoot(blockHash) else {
                return .rejected(.executedVerdictContradiction)
            }
            return applyAdmission(
                [facts],
                of: blockHash,
                materializedPostState: materializedPostState,
                stateDiff: stateDiff
            )
        }
    }

    /// Weigh a genesis root (§9.9 genesis admission). A chain may hold
    /// several; GHOST chooses among them (§9.4).
    ///
    /// - Root chain: only the configured genesis (`context.genesisCID`), with
    ///   its own grind (`rootWork`). Any other is `.protocolInvalid`.
    /// - Child chain: any genesis, with the work of a verified child proof of
    ///   exactly it (`evidence`), like `insertChildHeader`. No parent record
    ///   is asked: it is executed — continuity included — like any child
    ///   block, and excluded if invalid.
    ///
    /// Proof of content: the CID is computed from `block`, and `spec` must be
    /// the spec its `spec` field names (`.providerMalformedEvidence`
    /// otherwise); the tree then holds it as this root's (`specs`), and
    /// `childIndex` must be the one its `children` field names
    /// (`.protocolInvalid` otherwise): a genesis records its commitments
    /// like any block (§9.10). Emits the block fact and its work fact. A held
    /// genesis takes `addWork`.
    public mutating func insertGenesis(
        _ block: Block,
        spec: ChainSpec,
        childIndex: FlatDictionary<BlockHeader>,
        evidence: VerifiedChildEvidence? = nil
    ) -> ChainTreeAdmission {
        guard let context else { return .rejected(.notAcceptedAtCurrentChain) }
        guard let blockHash = try? BlockHeader(node: block).rawCID else {
            return .rejected(.proofOfWorkInvalid)
        }
        // A tree started at a settled block holds no genesis.
        guard settledHeight == nil else { return .rejected(.belowSettledRoot) }
        guard BlockImport.genesisAdmissible(block, blockHash: blockHash, context: context) else {
            return .rejected(.protocolInvalid)
        }
        let work: VerifiedWorkContribution
        if context.isRoot {
            guard evidence == nil else { return .rejected(.protocolInvalid) }
            guard let own = BlockImport.rootWork(of: block, blockHash: blockHash) else {
                return .rejected(.proofOfWorkInvalid)
            }
            work = own
        } else {
            guard let evidence else {
                return .rejected(.crossChainEvidenceRequired(.childProof(
                    chainPath: context.path, childCID: blockHash
                )))
            }
            guard CIDIdentity.canonicalString(evidence.childCID) == blockHash,
                  let proven = evidence.contribution else {
                return .rejected(.proofOfWorkInvalid)
            }
            work = proven
        }
        guard work.work > .zero else { return .rejected(.proofOfWorkInvalid) }
        guard ChainTree.binds(spec, to: block.spec.rawCID) else {
            return .rejected(.providerMalformedEvidence)
        }
        guard childIndex.isWellFormed,
              (try? HeaderImpl(node: childIndex).rawCID) == block.children.rawCID else {
            return .rejected(.protocolInvalid)
        }
        if contains(blockHash: blockHash) {
            // The spec is bound by CID above, so holding it here repairs a
            // tree restored without it.
            _ = holdSpec(spec, for: block.spec.rawCID)
            return addWork(work, to: blockHash)
        }
        guard acceptsWorkLocation(of: work.id, at: blockHash) else {
            return .rejected(.providerMalformedEvidence)
        }
        let facts = BlockImport.admissionFacts(
            blockHash: blockHash,
            block: block,
            contribution: work,
            kind: .block(nil, validated: false),
            childCommitments: childIndex.entries.mapValues(\.rawCID)
        )
        let admission = applyAdmission([facts], of: blockHash)
        if admission.update != nil {
            _ = holdSpec(spec, for: block.spec.rawCID)
        }
        return admission
    }

    /// Bootstrap a chain from its genesis: an empty tree, `insertGenesis`,
    /// then `connect` and `applyConnect` — the one path every root takes. A
    /// child genesis needs `evidence` (its proof) and its continuity in
    /// `parentFacts`; an invalid genesis is `.protocolInvalid`. Returns the
    /// one executed batch (block, work, validation), which restores the tree.
    public static func bootstrap(
        genesis genesisHeader: BlockHeader,
        evidence: VerifiedChildEvidence? = nil,
        fetcher: any Fetcher,
        context: ChainRuntimeContext,
        parentFacts: (any ParentChainFacts)? = nil,
        validationContext: ValidationContext = .current
    ) async -> Result<GenesisBootstrap, BlockImportError> {
        let block: Block
        switch await BlockImport.resolveBlock(genesisHeader, fetcher: fetcher) {
        case .failure(let failure): return .failure(failure)
        case .success(let resolved): block = resolved.block
        }
        guard let spec = try? await block.spec.resolve(fetcher: fetcher).node,
              let childIndex = try? await block.children.resolve(fetcher: fetcher).node else {
            return .failure(.unavailableEvidence)
        }
        var tree = ChainTree.empty(context: context)
        let inserted = tree.insertGenesis(
            block, spec: spec, childIndex: childIndex, evidence: evidence
        )
        guard let blockHash = inserted.update?.blockHash else {
            return .failure(inserted.failure ?? .protocolInvalid)
        }
        guard let job = tree.connectJob(for: blockHash) else {
            return .failure(.localVerificationFailure)
        }
        let verdict = await connect(
            job,
            fetcher: fetcher,
            parentFacts: parentFacts,
            validationContext: validationContext
        )
        if let failure = verdict.retryFailure { return .failure(failure) }
        guard case .valid(let facts, _, let stateDiff, _) = verdict.outcome,
              let executed = tree.applyConnect(verdict).update else {
            return .failure(.protocolInvalid)
        }
        return .success(GenesisBootstrap(
            tree: tree,
            facts: facts,
            stateDiff: stateDiff,
            materializedPostState: executed.materializedPostState
        ))
    }

    /// Apply the batches this API derived, in order, reporting what they
    /// emitted and the net canonical change. A batch that changed no weight
    /// (a validation of a held block) moves nothing: the projection reads
    /// weights and excluded roots only, and every mutation of either already
    /// brought it current.
    private mutating func applyAdmission(
        _ batches: [BlockImportBatch],
        of blockHash: String,
        excluded: Bool = false,
        materializedPostState: LatticeState? = nil,
        stateDiff: StateDiff? = nil
    ) -> ChainTreeAdmission {
        var commit: ChainCommit?
        var weighed: [String] = []
        for facts in batches {
            let submission: SubmissionResult?
            do {
                submission = try apply(facts)
            } catch {
                return .rejected(.localVerificationFailure)
            }
            commit = ChainCommit.composing(commit, then: submission?.commit)
            weighed += submission?.weighed ?? []
        }
        return .applied(ChainTreeUpdate(
            blockHash: blockHash,
            batches: batches,
            excluded: excluded,
            commit: commit,
            materializedPostState: materializedPostState,
            stateDiff: stateDiff,
            weighed: weighed
        ))
    }
}

private extension Block {
    /// This block with `parent` and `spec` for its links of those CIDs:
    /// the same block, with what is loaded under them.
    func linking(parent: VolumeImpl<Block>?, spec: VolumeImpl<ChainSpec>) -> Block {
        Block(
            version: version, parent: parent, transactions: transactions, target: target,
            nextTarget: nextTarget, spec: spec, parentState: parentState, prevState: prevState,
            postState: postState, children: children, height: height, timestamp: timestamp,
            rewardRecipient: rewardRecipient, nonce: nonce
        )
    }
}

extension ChainCommit {
    /// The net change of `first` then `second` against the projection before
    /// `first`: a block one added and the other removed moved nowhere.
    static func composing(_ first: ChainCommit?, then second: ChainCommit?) -> ChainCommit? {
        guard let first else { return second }
        guard let second else { return first }
        var added = first.canonicalBlocksAdded.filter {
            !second.canonicalBlocksRemoved.contains($0.key)
        }
        for (hash, height) in second.canonicalBlocksAdded
        where !first.canonicalBlocksRemoved.contains(hash) {
            added[hash] = height
        }
        let removed = first.canonicalBlocksRemoved
            .subtracting(second.canonicalBlocksAdded.keys)
            .union(second.canonicalBlocksRemoved.subtracting(first.canonicalBlocksAdded.keys))
        return ChainCommit(
            tipHash: second.tipHash,
            canonicalBlocksAdded: added,
            canonicalBlocksRemoved: removed
        )
    }
}
