package app.viaveritas.experiments.engine

private class Version(val main: List<Long>, val pre: List<String>)

private const val MAX_LENGTH = 256

private val MAIN_PART = Regex("""^\d{1,9}$""")
private val PRE_PART = Regex("""^[0-9A-Za-z-]+$""")
private val NUMERIC = Regex("""^\d+$""")

private fun parse(input: String): Version? {
    if (input.length > MAX_LENGTH) return null
    var text = input.trim()
    if (text.startsWith("v") || text.startsWith("V")) text = text.drop(1)
    text = text.substringBefore('+')
    val dash = text.indexOf('-')
    val mainText = if (dash == -1) text else text.substring(0, dash)
    val preText = if (dash == -1) "" else text.substring(dash + 1)

    val parts = mainText.split('.')
    if (parts.isEmpty() || parts.any { !MAIN_PART.matches(it) }) return null
    val pre = if (preText.isEmpty()) emptyList() else preText.split('.')
    if (pre.any { !PRE_PART.matches(it) }) return null
    return Version(parts.map { it.toLong() }, pre)
}

/**
 * How two versions compare (-1, 0, 1), semver's way with any number of parts (`2.1` is `2.1.0`) and a leading `v`
 * allowed; null when either isn't a version. Build metadata (`+…`) is ignored, and pre-releases come before their
 * release (`2.0.0-rc.1` < `2.0.0`). Text longer than 256 characters isn't a version.
 *
 * @param a A version.
 * @param b Another version.
 * @return -1 when [a] comes first, 0 when they are equal, 1 when [b] comes first; null when either isn't a version.
 */
public fun compareVersions(a: String, b: String): Int? {
    val x = parse(a) ?: return null
    val y = parse(b) ?: return null
    for (i in 0 until maxOf(x.main.size, y.main.size)) {
        val diff = (x.main.getOrNull(i) ?: 0) - (y.main.getOrNull(i) ?: 0)
        if (diff != 0L) return if (diff > 0) 1 else -1
    }
    if (x.pre.isEmpty() || y.pre.isEmpty()) return if (x.pre.size == y.pre.size) 0 else if (x.pre.isNotEmpty()) -1 else 1
    for (i in 0 until maxOf(x.pre.size, y.pre.size)) {
        val p = x.pre.getOrNull(i) ?: return -1
        val q = y.pre.getOrNull(i) ?: return 1
        val pn = NUMERIC.matches(p)
        val qn = NUMERIC.matches(q)
        if (pn && qn) {
            val diff = compareDigits(p, q)
            if (diff != 0) return diff
        } else if (pn != qn) {
            return if (pn) -1 else 1
        } else if (p != q) {
            return if (p < q) -1 else 1
        }
    }
    return 0
}

// Exactly, however many digits: a number's parse would round long ones together.
private fun compareDigits(a: String, b: String): Int {
    val x = a.trimStart('0')
    val y = b.trimStart('0')
    if (x.length != y.length) return if (x.length < y.length) -1 else 1
    return if (x == y) 0 else if (x < y) -1 else 1
}

/**
 * Whether [value] reads as a version, as [compareVersions] reads it.
 *
 * @param value Any text.
 * @return True for `2`, `2.1.0`, `v2.1.0-beta.3+build.7`; false for `2.x` or `latest`.
 */
public fun isVersion(value: String): Boolean = parse(value) != null
