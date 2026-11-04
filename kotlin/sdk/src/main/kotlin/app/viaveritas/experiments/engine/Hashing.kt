package app.viaveritas.experiments.engine

/**
 * MurmurHash3 x86 32-bit of the string's UTF-8 bytes, unsigned: the hash every SDK buckets devices with.
 *
 * @param input The text to hash.
 * @param seed The hash's seed; the engine uses 0.
 * @return The hash, 0 to 4294967295 (a [Long], since it is unsigned).
 */
public fun murmur3(input: String, seed: Int = 0): Long {
    val c1 = 0xcc9e2d51.toInt()
    val c2 = 0x1b873593
    val data = input.toByteArray(Charsets.UTF_8)
    val length = data.size
    val blocks = length and 3.inv()
    var h = seed

    var i = 0
    while (i < blocks) {
        var k = (data[i].toInt() and 0xff) or ((data[i + 1].toInt() and 0xff) shl 8) or ((data[i + 2].toInt() and 0xff) shl 16) or ((data[i + 3].toInt() and 0xff) shl 24)
        k *= c1
        k = (k shl 15) or (k ushr 17)
        k *= c2
        h = h xor k
        h = (h shl 13) or (h ushr 19)
        h = h * 5 + 0xe6546b64.toInt()
        i += 4
    }

    val rest = length and 3
    if (rest > 0) {
        var k = 0
        if (rest == 3) k = k xor ((data[blocks + 2].toInt() and 0xff) shl 16)
        if (rest >= 2) k = k xor ((data[blocks + 1].toInt() and 0xff) shl 8)
        k = k xor (data[blocks].toInt() and 0xff)
        k *= c1
        k = (k shl 15) or (k ushr 17)
        k *= c2
        h = h xor k
    }

    h = h xor length
    h = h xor (h ushr 16)
    h *= 0x85ebca6b.toInt()
    h = h xor (h ushr 13)
    h *= 0xc2b2ae35.toInt()
    h = h xor (h ushr 16)
    return h.toLong() and 0xffffffffL
}

/** How rollouts are counted: hundredths of a percent, as buckets of 0–9999. */
public const val COVERAGE_SCALE: Int = 10_000

/**
 * Where an id falls for a salt, 0 to 9999: in a rollout of coverage `c` when below `c`.
 *
 * @param salt The rollout's, experiment's, layer's or holdout's salt.
 * @param id What the device is bucketed by, as text.
 * @return `murmur3("salt:id") % 10000`.
 */
public fun bucket(salt: String, id: String): Int = (murmur3("$salt:$id") % COVERAGE_SCALE).toInt()
