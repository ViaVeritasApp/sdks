package app.viaveritas.experiments.engine

import app.viaveritas.core.Scalar
import app.viaveritas.core.jsNumber
import app.viaveritas.core.jsString
import app.viaveritas.core.scalar
import app.viaveritas.core.textOrNull
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject

// The longest text a context takes: a value an SDK's app passes beyond it is absent there as here.
private const val MAX_TEXT = 1024

/** An attribute as its type reads it; null when missing, empty, too long, or not of that type. */
internal fun attributeValue(type: String?, raw: JsonElement?): Scalar? {
    val value = raw.scalar() ?: return null
    if (value == Scalar.Text("") || (value is Scalar.Text && value.value.length > MAX_TEXT)) return null
    return when (type) {
        "number" -> {
            val number = when (value) {
                is Scalar.Number -> value.value
                is Scalar.Text -> jsNumber(value.value)
                is Scalar.Bool -> return null
            }
            if (number.isFinite()) Scalar.Number(number) else null
        }
        "boolean" -> when (value) {
            is Scalar.Bool -> value
            Scalar.Text("true") -> Scalar.Bool(true)
            Scalar.Text("false") -> Scalar.Bool(false)
            else -> null
        }
        "string", "version" -> when (value) {
            is Scalar.Text -> value
            is Scalar.Number -> Scalar.Text(jsString(value.value))
            is Scalar.Bool -> Scalar.Text(value.value.toString())
        }
        else -> null
    }
}

private fun compare(type: String, actual: Scalar, expected: JsonElement?): Int? {
    if (type == "version") {
        val other = (expected.scalar() as? Scalar.Text)?.value ?: return null
        return compareVersions((actual as Scalar.Text).value, other)
    }
    if (type == "number") {
        val other = (attributeValue("number", expected) as? Scalar.Number)?.value ?: return null
        val mine = (actual as Scalar.Number).value
        // As JavaScript compares: 0 and -0 are equal, which `compareTo` doesn't hold.
        return if (mine > other) 1 else if (mine < other) -1 else 0
    }
    val other = attributeValue(type, expected) ?: return null
    return if (actual == other) 0 else null
}

private fun equals(type: String, actual: Scalar, expected: JsonElement?) = compare(type, actual, expected) == 0

/**
 * Whether the context is in the node's audience. A comparison with an attribute the device didn't send never holds
 * (`neq` included); `exists` is how to ask for one, and `not` for its absence. A node deeper than 8 levels fails the whole
 * condition.
 *
 * @param node A condition, a segment test, or a group (`all`, `any`, `not`), as JSON; null matches everyone.
 * @param context The device's attributes.
 * @param ruleset The app's rules, for the attributes' types and the segments.
 * @return Whether the device is in the audience.
 */
public fun matches(node: JsonElement?, context: Map<String, JsonElement>, ruleset: Ruleset): Boolean = match(node, context, ruleset, 0) == true

// null: a node deeper than 8 levels, which fails the whole condition, so `not` and `nin_segment` can't turn it around.
private fun match(node: JsonElement?, context: Map<String, JsonElement>, ruleset: Ruleset, depth: Int): Boolean? {
    if (node == null || node is JsonNull) return true
    if (depth > 8) return null
    val obj = node as? JsonObject ?: return false

    obj["all"]?.let { all ->
        for (it in (all as? JsonArray).orEmpty()) {
            val result = match(it, context, ruleset, depth + 1)
            if (result != true) return result
        }
        return true
    }
    obj["any"]?.let { any ->
        for (it in (any as? JsonArray).orEmpty()) {
            val result = match(it, context, ruleset, depth + 1)
            if (result != false) return result
        }
        return false
    }
    obj["not"]?.let { not ->
        val result = match(not, context, ruleset, depth + 1) ?: return null
        return !result
    }

    val operator = obj["operator"].textOrNull
    obj["segment_id"].textOrNull?.let { segmentId ->
        val segment = ruleset.segments[segmentId] ?: return false
        val inside = match(segment, context, ruleset, depth + 1) ?: return null
        return if (operator == "in_segment") inside else !inside
    }

    val attribute = obj["attribute"].textOrNull ?: return false
    val type = ruleset.attributes[attribute]
    val actual = attributeValue(type, context[attribute])
    if (operator == "exists") return actual != null
    if (actual == null || type == null) return false

    val expected = obj["value"]
    return when (operator) {
        "eq" -> equals(type, actual, expected)
        "neq" -> !equals(type, actual, expected)
        "in" -> (expected as? JsonArray)?.any { equals(type, actual, it) } ?: false
        "nin" -> (expected as? JsonArray)?.let { list -> list.none { equals(type, actual, it) } } ?: false
        "contains", "starts_with", "ends_with" -> {
            val text = (actual as? Scalar.Text)?.value
            val part = (expected.scalar() as? Scalar.Text)?.value
            if (type != "string" || text == null || part == null) false
            else when (operator) { "contains" -> text.contains(part); "starts_with" -> text.startsWith(part); else -> text.endsWith(part) }
        }
        "gt", "gte", "lt", "lte" -> {
            if (type != "number" && type != "version") return false
            val order = compare(type, actual, expected) ?: return false
            when (operator) { "gt" -> order > 0; "gte" -> order >= 0; "lt" -> order < 0; else -> order <= 0 }
        }
        else -> false
    }
}
