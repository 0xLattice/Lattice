import cashew
import Foundation
import LatticePrimitives

extension Transaction {
    /// The consensus signature rule: at least one signature must be present,
    /// every key must be canonical, and every signature under a verified key
    /// type must verify over the lattice-tx-v1 envelope preimage. A
    /// signature under any other key type is accepted as it is
    /// (`CryptoUtils.SignatureRule.unverified`). Requires a resolved body.
    public func signaturesAreValid() -> Bool {
        guard let bodyNode = body.node else { return false }
        return signaturesAreValid(bodyNode)
    }

    private func signaturesAreValid(_ bodyNode: TransactionBody) -> Bool {
        guard let (signatures, byteStringKeys) = Self.normalized(
            signatures, byteStringKeys: byteStringSignatureKeys
        ), !signatures.isEmpty else {
            return false
        }
        for (publicKeyHex, signature) in signatures {
            switch CryptoUtils.signatureRule(forPublicKeyHex: publicKeyHex) {
            case nil: return false
            case .unverified: continue
            case .ed25519, .slhDSASHA2128s: break
            }
            // One form per key type, so one signature has one encoding.
            if !Self.signatureForm(isByteString: byteStringKeys.contains(publicKeyHex), fitsKey: publicKeyHex) {
                return false
            }
            if !TransactionSigning.verify(body: bodyNode, bodyCID: body.rawCID, signature: signature, publicKeyHex: publicKeyHex) {
                return false
            }
        }
        return true
    }

    /// THE consensus signer-coverage rule: the set of signing keys (by derived
    /// address) must equal the body's declared `signers` exactly. Consumed by
    /// block validation and by node-side admission — one definition so the two
    /// cannot drift. Requires a resolved body.
    public func signaturesMatchSigners() -> Bool {
        guard let bodyNode = body.node else { return false }
        return signaturesMatchSigners(bodyNode)
    }

    private func signaturesMatchSigners(_ bodyNode: TransactionBody) -> Bool {
        guard let signatures = Self.normalized(
            signatures, byteStringKeys: byteStringSignatureKeys
        )?.signatures else { return false }
        let signatureHashes = Set(signatures.keys.map {
            CryptoUtils.createAddress(from: $0)
        })
        let signerSet = Set(bodyNode.signers)
        return signatureHashes == signerSet
    }

    private func validateSignaturesAndResolve(
        fetcher: Fetcher,
        checksSignatures: Bool = true
    ) async throws -> TransactionBody? {
        let resolvedBody = try await body.resolve(fetcher: fetcher)
        guard let bodyNode = resolvedBody.node else { throw ValidationErrors.transactionNotResolved }
        if checksSignatures, !signaturesAreValid(bodyNode) || !signaturesMatchSigners(bodyNode) {
            return nil
        }
        return bodyNode
    }

    func validateTransactionForGenesis(fetcher: Fetcher) async throws -> Bool {
        let resolvedBody = try await body.resolve(fetcher: fetcher)
        guard let bodyNode = resolvedBody.node else {
            throw ValidationErrors.transactionNotResolved
        }
        if !bodyNode.stateAtomsAreValid() { return false }
        if !bodyNode.accountActionsAreValid() { return false }
        if !bodyNode.actionsAreValid() { return false }
        if !bodyNode.depositActions.isEmpty { return false }
        if !bodyNode.withdrawalActions.isEmpty { return false }
        if !bodyNode.receiptActions.isEmpty { return false }
        return true
    }

    /// `checksSignatures: false` leaves out the two signature rules, for a
    /// caller that has already judged this transaction by them.
    public func validateTransactionForNexus(fetcher: Fetcher, checksSignatures: Bool = true) async throws -> Bool {
        guard let bodyNode = try await validateSignaturesAndResolve(
            fetcher: fetcher, checksSignatures: checksSignatures
        ) else { return false }
        if !bodyNode.stateAtomsAreValid() { return false }
        if !bodyNode.accountActionsAreValid() { return false }
        if !bodyNode.actionsAreValid() { return false }
        if !bodyNode.receiptActionsAreValid() { return false }
        if !bodyNode.depositActionsAreValid() { return false }
        if !bodyNode.withdrawalActionsAreValid() { return false }
        return true
    }

    func validateTransaction(directory: String, prevState: LatticeState, parentState: LatticeState, fetcher: Fetcher) async throws -> Bool {
        guard let bodyNode = try await validateSignaturesAndResolve(fetcher: fetcher) else { return false }
        if !bodyNode.stateAtomsAreValid() { return false }
        if !bodyNode.receiptActionsAreValid() { return false }
        if !bodyNode.accountActionsAreValid() { return false }
        if !bodyNode.actionsAreValid() { return false }
        if !bodyNode.depositActionsAreValid() { return false }
        if !bodyNode.withdrawalActionsAreValid() { return false }
        if try await !bodyNode.withdrawalsAreValid(directory: directory, prevState: prevState, parentState: parentState, fetcher: fetcher) { return false }
        return true
    }
}
