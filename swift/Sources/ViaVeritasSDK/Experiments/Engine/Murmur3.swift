/// MurmurHash3 x86 32-bit of the string's UTF-8 bytes, unsigned: the hash every SDK buckets devices with.
///
/// - Parameters:
///   - input: The text to hash.
///   - seed: The hash's seed; the engine uses 0.
/// - Returns: The hash.
public func murmur3(_ input: String, seed: UInt32 = 0) -> UInt32 {
    let c1: UInt32 = 0xcc9e_2d51
    let c2: UInt32 = 0x1b87_3593
    let data = Array(input.utf8)
    let length = data.count
    let blocks = length & ~3
    var h = seed

    var i = 0
    while i < blocks {
        var k = UInt32(data[i]) | UInt32(data[i + 1]) << 8 | UInt32(data[i + 2]) << 16 | UInt32(data[i + 3]) << 24
        k = k &* c1
        k = (k << 15) | (k >> 17)
        k = k &* c2
        h ^= k
        h = (h << 13) | (h >> 19)
        h = h &* 5 &+ 0xe654_6b64
        i += 4
    }

    let rest = length & 3
    if rest > 0 {
        var k: UInt32 = 0
        if rest == 3 { k ^= UInt32(data[blocks + 2]) << 16 }
        if rest >= 2 { k ^= UInt32(data[blocks + 1]) << 8 }
        k ^= UInt32(data[blocks])
        k = k &* c1
        k = (k << 15) | (k >> 17)
        k = k &* c2
        h ^= k
    }

    h ^= UInt32(truncatingIfNeeded: length)
    h ^= h >> 16
    h = h &* 0x85eb_ca6b
    h ^= h >> 13
    h = h &* 0xc2b2_ae35
    h ^= h >> 16
    return h
}

/// How rollouts are counted: hundredths of a percent, as buckets of 0–9999.
public let coverageScale = 10_000

/// Where an id falls for a salt, 0 to 9999: in a rollout of coverage `c` when below `c`.
///
/// - Parameters:
///   - salt: The rollout's, experiment's, layer's or holdout's salt.
///   - id: What the device is bucketed by, as text.
/// - Returns: `murmur3("salt:id") % 10000`.
public func bucket(_ salt: String, _ id: String) -> Int {
    Int(murmur3("\(salt):\(id)") % UInt32(coverageScale))
}
