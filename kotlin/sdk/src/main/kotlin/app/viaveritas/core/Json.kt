package app.viaveritas.core

import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.doubleOrNull
import java.math.BigDecimal

/** What a JSON primitive is: text, yes or no, a number, or null; as JavaScript would tell them apart. */
public sealed interface Scalar {
    public data class Text(val value: String) : Scalar
    public data class Bool(val value: Boolean) : Scalar
    public data class Number(val value: Double) : Scalar
}

/** A JSON element as a scalar; null for null, an array or an object. */
public fun JsonElement?.scalar(): Scalar? {
    if (this !is JsonPrimitive || this is JsonNull) return null
    if (isString) return Scalar.Text(content)
    booleanOrNull?.let { return Scalar.Bool(it) }
    return doubleOrNull?.let { Scalar.Number(it) }
}

public val JsonElement?.textOrNull: String? get() = (scalar() as? Scalar.Text)?.value
public val JsonElement?.boolOrNull: Boolean? get() = (scalar() as? Scalar.Bool)?.value
public val JsonElement?.numberOrNull: Double? get() = (scalar() as? Scalar.Number)?.value

/** JavaScript's `String(number)`, so an id or a value reads the same as on the API: `5`, not `5.0`. */
public fun jsString(number: Double): String {
    if (number.isNaN()) return "NaN"
    if (number.isInfinite()) return if (number < 0) "-Infinity" else "Infinity"
    if (number == 0.0) return "0"
    if (number == Math.rint(number) && Math.abs(number) < 1e21) {
        return if (Math.abs(number) < 9e18) number.toLong().toString() else BigDecimal(number).toPlainString()
    }
    val text = number.toString()
    val at = text.indexOf('E')
    if (at < 0) return text
    val mantissa = text.substring(0, at).removeSuffix(".0")
    val exponent = text.substring(at + 1)
    return "${mantissa}e${if (exponent.startsWith("-")) exponent else "+$exponent"}"
}

private val DECIMAL = Regex("""^[+-]?(\d+\.?\d*|\.\d+)([eE][+-]?\d+)?$""")

/** JavaScript's `Number(text)` for what rules compare: trimmed, hex, binary and octal read, an empty text 0, anything else NaN. */
public fun jsNumber(text: String): Double {
    val trimmed = text.trim()
    if (trimmed.isEmpty()) return 0.0
    if (trimmed == "Infinity" || trimmed == "+Infinity") return Double.POSITIVE_INFINITY
    if (trimmed == "-Infinity") return Double.NEGATIVE_INFINITY
    val lower = trimmed.lowercase()
    for ((prefix, radix) in listOf("0x" to 16, "0b" to 2, "0o" to 8)) {
        if (lower.startsWith(prefix)) return lower.drop(2).toULongOrNull(radix)?.toDouble() ?: Double.NaN
    }
    return if (DECIMAL.matches(trimmed)) trimmed.toDouble() else Double.NaN
}

/** JSON with object keys sorted: how two values are compared (a prerequisite's, a vector's). */
public fun canonicalJson(value: JsonElement?): String = when (value) {
    null, JsonNull -> "null"
    is JsonObject -> value.keys.sorted().joinToString(",", "{", "}") { "${JsonPrimitive(it)}:${canonicalJson(value[it])}" }
    is JsonArray -> value.joinToString(",", "[", "]") { canonicalJson(it) }
    is JsonPrimitive -> when (val scalar = value.scalar()) {
        is Scalar.Number -> if (scalar.value.isFinite()) jsString(scalar.value) else "null"
        is Scalar.Bool -> scalar.value.toString()
        is Scalar.Text -> JsonPrimitive(scalar.value).toString()
        null -> "null"
    }
}
