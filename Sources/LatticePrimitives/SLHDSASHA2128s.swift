import Crypto
import Foundation

/// SLH-DSA-SHA2-128s, the stateless hash-based signature scheme of FIPS 205.
///
/// Its security rests on SHA-256 alone, the hash Lattice already depends on
/// for proof of work and content addresses. Verification here is a consensus
/// rule: it accepts exactly the signatures FIPS 205 `slh_verify` accepts for
/// an empty context string, and nothing else.
///
/// Section and algorithm numbers refer to FIPS 205 (August 2024).
public enum SLHDSASHA2128s {
    public static let publicKeySize = 32
    public static let privateKeySize = 64
    public static let signatureSize = 7_856

    // Table 2, SLH-DSA-SHA2-128s.
    static let n = 16
    static let h = 63
    static let d = 7
    static let hPrime = 9
    static let a = 12
    static let k = 14
    static let w = 16
    static let len1 = 32
    static let len2 = 3
    static let len = 35

    static let forsSignatureSize = k * (a + 1) * n
    static let xmssSignatureSize = (len + hPrime) * n

    // MARK: - Public interface (pure SLH-DSA, empty context)

    /// FIPS 205 Algorithm 24 with an empty context string.
    public static func isValidSignature(_ signature: Data, for message: Data, publicKey: Data) -> Bool {
        guard signature.count == signatureSize, publicKey.count == publicKeySize else { return false }
        return verifyInternal(
            message: pureMessage(message),
            signature: [UInt8](signature),
            publicKey: [UInt8](publicKey)
        )
    }

    /// FIPS 205 Algorithm 22 with an empty context string, in its
    /// deterministic variant: the same key and message give the same
    /// signature.
    public static func signature(for message: Data, privateKey: Data) -> Data? {
        guard privateKey.count == privateKeySize else { return nil }
        let key = [UInt8](privateKey)
        return Data(signInternal(
            message: pureMessage(message),
            privateKey: key,
            optRand: Array(key[2 * n..<3 * n])
        ))
    }

    /// A new private key: `SK.seed || SK.prf || PK.seed || PK.root`.
    public static func generatePrivateKey() -> Data {
        var generator = SystemRandomNumberGenerator()
        let random = (0..<3 * n).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
        return Data(keyGenInternal(
            skSeed: Array(random[0..<n]),
            skPrf: Array(random[n..<2 * n]),
            pkSeed: Array(random[2 * n..<3 * n])
        ))
    }

    /// The public key `PK.seed || PK.root` of a private key, or nil when the
    /// private key's root does not belong to its seeds.
    public static func publicKey(forPrivateKey privateKey: Data) -> Data? {
        guard privateKey.count == privateKeySize else { return nil }
        let key = [UInt8](privateKey)
        let rebuilt = keyGenInternal(
            skSeed: Array(key[0..<n]),
            skPrf: Array(key[n..<2 * n]),
            pkSeed: Array(key[2 * n..<3 * n])
        )
        guard rebuilt == key else { return nil }
        return Data(key[2 * n..<4 * n])
    }

    /// `M' = 0x00 || len(ctx) || ctx || M` with an empty context (Algorithm 22).
    static func pureMessage(_ message: Data) -> [UInt8] {
        [0, 0] + [UInt8](message)
    }

    // MARK: - Internal interface (section 9)

    /// Algorithm 18, `slh_keygen_internal`.
    static func keyGenInternal(skSeed: [UInt8], skPrf: [UInt8], pkSeed: [UInt8]) -> [UInt8] {
        let hashes = Hashes(pkSeed: pkSeed)
        var adrs = Address()
        adrs.layer = UInt8(d - 1)
        let root = xmssNode(skSeed: skSeed, index: 0, height: hPrime, hashes: hashes, adrs: &adrs)
        return skSeed + skPrf + pkSeed + root
    }

    /// Algorithm 19, `slh_sign_internal`.
    static func signInternal(message: [UInt8], privateKey: [UInt8], optRand: [UInt8]) -> [UInt8] {
        let skSeed = Array(privateKey[0..<n])
        let skPrf = Array(privateKey[n..<2 * n])
        let pkSeed = Array(privateKey[2 * n..<3 * n])
        let pkRoot = Array(privateKey[3 * n..<4 * n])
        let hashes = Hashes(pkSeed: pkSeed)

        var mac = HMAC<SHA256>(key: SymmetricKey(data: skPrf))
        mac.update(data: optRand)
        mac.update(data: message)
        let randomizer = Array(mac.finalize().prefix(n))

        let digest = messageDigest(randomizer: randomizer, pkSeed: pkSeed, pkRoot: pkRoot, message: message)
        var adrs = Address()
        adrs.tree = digest.tree
        adrs.setType(.forsTree)
        adrs.keyPair = digest.leaf

        var signature = randomizer
        signature.reserveCapacity(signatureSize)
        let forsSignature = forsSign(md: digest.md, skSeed: skSeed, hashes: hashes, adrs: adrs)
        signature += forsSignature
        let forsPublicKey = forsPublicKeyFromSignature(forsSignature[...], md: digest.md, hashes: hashes, adrs: adrs)

        // Algorithm 12, `ht_sign`.
        var tree = digest.tree
        var leaf = digest.leaf
        var root = forsPublicKey
        for layer in 0..<d {
            var layerAdrs = Address()
            layerAdrs.layer = UInt8(layer)
            layerAdrs.tree = tree
            let xmssSignature = xmssSign(root, skSeed: skSeed, index: leaf, hashes: hashes, adrs: layerAdrs)
            signature += xmssSignature
            root = xmssPublicKeyFromSignature(xmssSignature[...], index: leaf, message: root, hashes: hashes, adrs: layerAdrs)
            leaf = UInt32(tree & UInt64((1 << hPrime) - 1))
            tree >>= UInt64(hPrime)
        }
        return signature
    }

    /// Algorithm 20, `slh_verify_internal`.
    static func verifyInternal(message: [UInt8], signature: [UInt8], publicKey: [UInt8]) -> Bool {
        guard signature.count == signatureSize, publicKey.count == publicKeySize else { return false }
        let pkSeed = Array(publicKey[0..<n])
        let pkRoot = Array(publicKey[n..<2 * n])
        let hashes = Hashes(pkSeed: pkSeed)

        let randomizer = Array(signature[0..<n])
        let forsSignature = signature[n..<n + forsSignatureSize]
        let digest = messageDigest(randomizer: randomizer, pkSeed: pkSeed, pkRoot: pkRoot, message: message)

        var adrs = Address()
        adrs.tree = digest.tree
        adrs.setType(.forsTree)
        adrs.keyPair = digest.leaf
        var node = forsPublicKeyFromSignature(forsSignature, md: digest.md, hashes: hashes, adrs: adrs)

        // Algorithm 13, `ht_verify`.
        var tree = digest.tree
        var leaf = digest.leaf
        var offset = n + forsSignatureSize
        for layer in 0..<d {
            var layerAdrs = Address()
            layerAdrs.layer = UInt8(layer)
            layerAdrs.tree = tree
            node = xmssPublicKeyFromSignature(
                signature[offset..<offset + xmssSignatureSize],
                index: leaf, message: node, hashes: hashes, adrs: layerAdrs
            )
            offset += xmssSignatureSize
            leaf = UInt32(tree & UInt64((1 << hPrime) - 1))
            tree >>= UInt64(hPrime)
        }
        return node == pkRoot
    }

    // MARK: - Message digest (section 11.2, H_msg)

    struct Digest {
        let md: [UInt8]
        let tree: UInt64
        let leaf: UInt32
    }

    static func messageDigest(randomizer: [UInt8], pkSeed: [UInt8], pkRoot: [UInt8], message: [UInt8]) -> Digest {
        var inner = SHA256()
        inner.update(data: randomizer)
        inner.update(data: pkSeed)
        inner.update(data: pkRoot)
        inner.update(data: message)
        // MGF1-SHA-256 with a 30-byte output is one block, counter 0.
        var outer = SHA256()
        outer.update(data: randomizer)
        outer.update(data: pkSeed)
        outer.update(data: Array(inner.finalize()))
        outer.update(data: [0, 0, 0, 0] as [UInt8])
        let digest = Array(outer.finalize())

        // md: ceil(k*a / 8) = 21 bytes; tree index: 7 bytes mod 2^54;
        // leaf index: 2 bytes mod 2^9.
        let md = Array(digest[0..<21])
        var tree: UInt64 = 0
        for byte in digest[21..<28] { tree = tree << 8 | UInt64(byte) }
        tree &= (1 << UInt64(h - hPrime)) - 1
        let leaf = (UInt32(digest[28]) << 8 | UInt32(digest[29])) & UInt32((1 << hPrime) - 1)
        return Digest(md: md, tree: tree, leaf: leaf)
    }

    // MARK: - Addresses (section 4.2) and tweakable hashes (section 11.2.1)

    enum AddressType: UInt8 {
        case wotsHash = 0, wotsPublicKey, tree, forsTree, forsRoots, wotsPRF, forsPRF
    }

    /// The compressed 22-byte address `ADRSc`. `chain` doubles as the tree
    /// height and `hash` as the tree index, as in the standard.
    struct Address {
        var layer: UInt8 = 0
        var tree: UInt64 = 0
        var type: UInt8 = 0
        var keyPair: UInt32 = 0
        var chain: UInt32 = 0
        var hash: UInt32 = 0

        /// `setTypeAndClear`.
        mutating func setType(_ newType: AddressType) {
            type = newType.rawValue
            keyPair = 0
            chain = 0
            hash = 0
        }

        func write(into buffer: inout [UInt8]) {
            buffer[0] = layer
            for i in 0..<8 { buffer[1 + i] = UInt8(truncatingIfNeeded: tree >> UInt64(56 - 8 * i)) }
            buffer[9] = type
            for i in 0..<4 {
                let shift = UInt32(24 - 8 * i)
                buffer[10 + i] = UInt8(truncatingIfNeeded: keyPair >> shift)
                buffer[14 + i] = UInt8(truncatingIfNeeded: chain >> shift)
                buffer[18 + i] = UInt8(truncatingIfNeeded: hash >> shift)
            }
        }
    }

    /// F, H, T_l and PRF are one function for this parameter set:
    /// `Trunc_n(SHA-256(PK.seed || 0^48 || ADRSc || input))`. The first block
    /// is the same for every call under one key, so it is hashed once.
    struct Hashes {
        private let seeded: SHA256

        init(pkSeed: [UInt8]) {
            var hasher = SHA256()
            hasher.update(data: pkSeed)
            hasher.update(data: [UInt8](repeating: 0, count: 64 - SLHDSASHA2128s.n))
            seeded = hasher
        }

        func hash(_ adrs: Address, _ input: ArraySlice<UInt8>) -> [UInt8] {
            var hasher = seeded
            var compressed = [UInt8](repeating: 0, count: 22)
            adrs.write(into: &compressed)
            hasher.update(data: compressed)
            hasher.update(data: input)
            return Array(hasher.finalize().prefix(SLHDSASHA2128s.n))
        }

        func hash(_ adrs: Address, _ input: [UInt8]) -> [UInt8] {
            hash(adrs, input[...])
        }
    }

    // MARK: - WOTS+ (section 5)

    /// Algorithm 5, `chain`.
    static func chain(_ start: ArraySlice<UInt8>, from: Int, steps: Int, hashes: Hashes, adrs: inout Address) -> [UInt8] {
        var value = Array(start)
        for j in from..<from + steps {
            adrs.hash = UInt32(j)
            value = hashes.hash(adrs, value)
        }
        return value
    }

    /// The base-16 digits of a 16-byte message followed by its checksum
    /// (Algorithm 7, lines 1 to 7).
    static func wotsDigits(_ message: [UInt8]) -> [Int] {
        var digits: [Int] = []
        digits.reserveCapacity(len)
        for byte in message {
            digits.append(Int(byte >> 4))
            digits.append(Int(byte & 0x0f))
        }
        var checksum = 0
        for digit in digits { checksum += w - 1 - digit }
        // csum << 4, written as 2 bytes, read as 3 base-16 digits.
        checksum <<= 4
        digits.append(checksum >> 12 & 0x0f)
        digits.append(checksum >> 8 & 0x0f)
        digits.append(checksum >> 4 & 0x0f)
        return digits
    }

    /// Algorithm 6, `wots_pkGen`.
    static func wotsPublicKey(skSeed: [UInt8], hashes: Hashes, adrs: Address) -> [UInt8] {
        var adrs = adrs
        var skAdrs = adrs
        skAdrs.setType(.wotsPRF)
        skAdrs.keyPair = adrs.keyPair
        var ends: [UInt8] = []
        ends.reserveCapacity(len * n)
        for i in 0..<len {
            skAdrs.chain = UInt32(i)
            let secret = hashes.hash(skAdrs, skSeed)
            adrs.chain = UInt32(i)
            ends += chain(secret[...], from: 0, steps: w - 1, hashes: hashes, adrs: &adrs)
        }
        var pkAdrs = adrs
        pkAdrs.setType(.wotsPublicKey)
        pkAdrs.keyPair = adrs.keyPair
        return hashes.hash(pkAdrs, ends)
    }

    /// Algorithm 7, `wots_sign`.
    static func wotsSign(_ message: [UInt8], skSeed: [UInt8], hashes: Hashes, adrs: Address) -> [UInt8] {
        var adrs = adrs
        let digits = wotsDigits(message)
        var skAdrs = adrs
        skAdrs.setType(.wotsPRF)
        skAdrs.keyPair = adrs.keyPair
        var signature: [UInt8] = []
        signature.reserveCapacity(len * n)
        for i in 0..<len {
            skAdrs.chain = UInt32(i)
            let secret = hashes.hash(skAdrs, skSeed)
            adrs.chain = UInt32(i)
            signature += chain(secret[...], from: 0, steps: digits[i], hashes: hashes, adrs: &adrs)
        }
        return signature
    }

    /// Algorithm 8, `wots_pkFromSig`.
    static func wotsPublicKeyFromSignature(
        _ signature: ArraySlice<UInt8>, message: [UInt8], hashes: Hashes, adrs: Address
    ) -> [UInt8] {
        var adrs = adrs
        let digits = wotsDigits(message)
        var ends: [UInt8] = []
        ends.reserveCapacity(len * n)
        for i in 0..<len {
            adrs.chain = UInt32(i)
            let start = signature.startIndex + i * n
            ends += chain(signature[start..<start + n], from: digits[i], steps: w - 1 - digits[i], hashes: hashes, adrs: &adrs)
        }
        var pkAdrs = adrs
        pkAdrs.setType(.wotsPublicKey)
        pkAdrs.keyPair = adrs.keyPair
        return hashes.hash(pkAdrs, ends)
    }

    // MARK: - XMSS (section 6)

    /// Algorithm 9, `xmss_node`.
    static func xmssNode(skSeed: [UInt8], index: UInt32, height: Int, hashes: Hashes, adrs: inout Address) -> [UInt8] {
        if height == 0 {
            adrs.setType(.wotsHash)
            adrs.keyPair = index
            return wotsPublicKey(skSeed: skSeed, hashes: hashes, adrs: adrs)
        }
        let left = xmssNode(skSeed: skSeed, index: 2 * index, height: height - 1, hashes: hashes, adrs: &adrs)
        let right = xmssNode(skSeed: skSeed, index: 2 * index + 1, height: height - 1, hashes: hashes, adrs: &adrs)
        adrs.setType(.tree)
        adrs.chain = UInt32(height)
        adrs.hash = index
        return hashes.hash(adrs, left + right)
    }

    /// Algorithm 10, `xmss_sign`.
    static func xmssSign(_ message: [UInt8], skSeed: [UInt8], index: UInt32, hashes: Hashes, adrs: Address) -> [UInt8] {
        var adrs = adrs
        var authentication: [UInt8] = []
        authentication.reserveCapacity(hPrime * n)
        for j in 0..<hPrime {
            let sibling = (index >> UInt32(j)) ^ 1
            authentication += xmssNode(skSeed: skSeed, index: sibling, height: j, hashes: hashes, adrs: &adrs)
        }
        adrs.setType(.wotsHash)
        adrs.keyPair = index
        return wotsSign(message, skSeed: skSeed, hashes: hashes, adrs: adrs) + authentication
    }

    /// Algorithm 11, `xmss_pkFromSig`.
    static func xmssPublicKeyFromSignature(
        _ signature: ArraySlice<UInt8>, index: UInt32, message: [UInt8], hashes: Hashes, adrs: Address
    ) -> [UInt8] {
        var adrs = adrs
        adrs.setType(.wotsHash)
        adrs.keyPair = index
        let wotsEnd = signature.startIndex + len * n
        var node = wotsPublicKeyFromSignature(
            signature[signature.startIndex..<wotsEnd], message: message, hashes: hashes, adrs: adrs
        )
        adrs.setType(.tree)
        adrs.hash = index
        for level in 0..<hPrime {
            let sibling = signature[wotsEnd + level * n..<wotsEnd + (level + 1) * n]
            adrs.chain = UInt32(level + 1)
            if (index >> UInt32(level)) & 1 == 0 {
                adrs.hash /= 2
                node = hashes.hash(adrs, node + sibling)
            } else {
                adrs.hash = (adrs.hash - 1) / 2
                node = hashes.hash(adrs, Array(sibling) + node)
            }
        }
        return node
    }

    // MARK: - FORS (section 8)

    /// `base_2b(md, a, k)`: k indices of a = 12 bits each, big-endian.
    static func forsIndices(_ md: [UInt8]) -> [UInt32] {
        var indices: [UInt32] = []
        indices.reserveCapacity(k)
        var bits: UInt32 = 0
        var bitCount = 0
        var position = 0
        for _ in 0..<k {
            while bitCount < a {
                bits = bits << 8 | UInt32(md[position])
                position += 1
                bitCount += 8
            }
            bitCount -= a
            indices.append(bits >> UInt32(bitCount) & UInt32((1 << a) - 1))
        }
        return indices
    }

    /// Algorithm 14, `fors_skGen`.
    static func forsSecret(skSeed: [UInt8], index: UInt32, hashes: Hashes, adrs: Address) -> [UInt8] {
        var skAdrs = adrs
        skAdrs.setType(.forsPRF)
        skAdrs.keyPair = adrs.keyPair
        skAdrs.hash = index
        return hashes.hash(skAdrs, skSeed)
    }

    /// Algorithm 15, `fors_node`.
    static func forsNode(skSeed: [UInt8], index: UInt32, height: Int, hashes: Hashes, adrs: inout Address) -> [UInt8] {
        if height == 0 {
            let secret = forsSecret(skSeed: skSeed, index: index, hashes: hashes, adrs: adrs)
            adrs.chain = 0
            adrs.hash = index
            return hashes.hash(adrs, secret)
        }
        let left = forsNode(skSeed: skSeed, index: 2 * index, height: height - 1, hashes: hashes, adrs: &adrs)
        let right = forsNode(skSeed: skSeed, index: 2 * index + 1, height: height - 1, hashes: hashes, adrs: &adrs)
        adrs.chain = UInt32(height)
        adrs.hash = index
        return hashes.hash(adrs, left + right)
    }

    /// Algorithm 16, `fors_sign`.
    static func forsSign(md: [UInt8], skSeed: [UInt8], hashes: Hashes, adrs: Address) -> [UInt8] {
        var adrs = adrs
        let indices = forsIndices(md)
        var signature: [UInt8] = []
        signature.reserveCapacity(forsSignatureSize)
        for i in 0..<k {
            let base = UInt32(i) << UInt32(a)
            signature += forsSecret(skSeed: skSeed, index: base + indices[i], hashes: hashes, adrs: adrs)
            for j in 0..<a {
                let sibling = (indices[i] >> UInt32(j)) ^ 1
                let offset = UInt32(i) << UInt32(a - j)
                signature += forsNode(skSeed: skSeed, index: offset + sibling, height: j, hashes: hashes, adrs: &adrs)
            }
        }
        return signature
    }

    /// Algorithm 17, `fors_pkFromSig`.
    static func forsPublicKeyFromSignature(
        _ signature: ArraySlice<UInt8>, md: [UInt8], hashes: Hashes, adrs: Address
    ) -> [UInt8] {
        var adrs = adrs
        let indices = forsIndices(md)
        var roots: [UInt8] = []
        roots.reserveCapacity(k * n)
        for i in 0..<k {
            let start = signature.startIndex + i * (a + 1) * n
            adrs.chain = 0
            adrs.hash = UInt32(i) << UInt32(a) + indices[i]
            var node = hashes.hash(adrs, signature[start..<start + n])
            for j in 0..<a {
                let sibling = signature[start + (j + 1) * n..<start + (j + 2) * n]
                adrs.chain = UInt32(j + 1)
                if (indices[i] >> UInt32(j)) & 1 == 0 {
                    adrs.hash /= 2
                    node = hashes.hash(adrs, node + sibling)
                } else {
                    adrs.hash = (adrs.hash - 1) / 2
                    node = hashes.hash(adrs, Array(sibling) + node)
                }
            }
            roots += node
        }
        var pkAdrs = adrs
        pkAdrs.setType(.forsRoots)
        pkAdrs.keyPair = adrs.keyPair
        return hashes.hash(pkAdrs, roots)
    }
}
