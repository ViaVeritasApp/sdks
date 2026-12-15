package viaveritas

import (
	"bytes"
	"encoding/json"
	"math"
	"math/big"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"unicode"
)

// JSString is JavaScript's String(number), so an id or a value reads the same as on the API: 5, not 5.0. Every number
// the engine turns into text goes through it.
//
//	JSString(5)     // "5"
//	JSString(0.1)   // "0.1"
//	JSString(1e21)  // "1e+21"
//	JSString(1e-7)  // "1e-7"
func JSString(number float64) string {
	switch {
	case math.IsNaN(number):
		return "NaN"
	case math.IsInf(number, 1):
		return "Infinity"
	case math.IsInf(number, -1):
		return "-Infinity"
	case number == 0:
		return "0"
	}
	sign := ""
	if number < 0 {
		sign, number = "-", -number
	}
	// The shortest digits that read back as the same number, as JavaScript picks them; then its layout (ECMAScript's
	// Number::toString): plain from 1e-6 up to 1e21, an exponent outside.
	shortest := strconv.FormatFloat(number, 'e', -1, 64)
	at := strings.IndexByte(shortest, 'e')
	digits := strings.Replace(shortest[:at], ".", "", 1)
	exponent, _ := strconv.Atoi(shortest[at+1:])
	k, n := len(digits), exponent+1
	switch {
	case k <= n && n <= 21:
		return sign + digits + strings.Repeat("0", n-k)
	case 0 < n && n <= 21:
		return sign + digits[:n] + "." + digits[n:]
	case -6 < n && n <= 0:
		return sign + "0." + strings.Repeat("0", -n) + digits
	}
	mark := "+"
	if n-1 < 0 {
		mark = "-"
	}
	power := strconv.Itoa(int(math.Abs(float64(n - 1))))
	if k == 1 {
		return sign + digits + "e" + mark + power
	}
	return sign + digits[:1] + "." + digits[1:] + "e" + mark + power
}

var decimalNumber = regexp.MustCompile(`^[+-]?(\d+(\.\d*)?|\.\d+)([eE][+-]?\d+)?$`)

// The longest text JSNumber reads; anything longer is NaN.
const maxNumberText = 1024

// JSNumber is JavaScript's Number(text) for what rules compare: trimmed, hex, binary and octal read, an empty text 0,
// anything else NaN, and so is a text over 1024 characters. Every text the engine reads as a number goes through it.
//
//	JSNumber(" 17 ") // 17
//	JSNumber("0x10") // 16
//	JSNumber("")     // 0
//	JSNumber("abc")  // NaN
func JSNumber(text string) float64 {
	if textLength(text) > maxNumberText {
		return math.NaN()
	}
	trimmed := strings.TrimFunc(text, func(r rune) bool { return unicode.IsSpace(r) || r == 0xFEFF })
	switch trimmed {
	case "":
		return 0
	case "Infinity", "+Infinity":
		return math.Inf(1)
	case "-Infinity":
		return math.Inf(-1)
	}
	lower := strings.ToLower(trimmed)
	for prefix, base := range map[string]int{"0x": 16, "0b": 2, "0o": 8} {
		if strings.HasPrefix(lower, prefix) {
			value, ok := new(big.Int).SetString(lower[2:], base)
			if !ok {
				return math.NaN()
			}
			number, _ := new(big.Float).SetInt(value).Float64()
			return number
		}
	}
	if !decimalNumber.MatchString(trimmed) {
		return math.NaN()
	}
	// Past float64's range ParseFloat answers ±Inf or 0 with an error, as JavaScript reads it too.
	number, _ := strconv.ParseFloat(trimmed, 64)
	return number
}

// toNumber is a Go number of any kind as JavaScript holds it, a float64; ok is false for anything else.
func toNumber(value any) (float64, bool) {
	switch it := value.(type) {
	case float64:
		return it, true
	case float32:
		return float64(it), true
	case int:
		return float64(it), true
	case int8:
		return float64(it), true
	case int16:
		return float64(it), true
	case int32:
		return float64(it), true
	case int64:
		return float64(it), true
	case uint:
		return float64(it), true
	case uint8:
		return float64(it), true
	case uint16:
		return float64(it), true
	case uint32:
		return float64(it), true
	case uint64:
		return float64(it), true
	case json.Number:
		number, err := it.Float64()
		return number, err == nil
	}
	return 0, false
}

// jsText is JavaScript's String(value): how a bucketing id or a version is read from any attribute.
func jsText(value any) string {
	if number, ok := toNumber(value); ok {
		return JSString(number)
	}
	switch it := value.(type) {
	case nil:
		return "null"
	case string:
		return it
	case bool:
		return strconv.FormatBool(it)
	case []any:
		parts := make([]string, len(it))
		for i, part := range it {
			if part != nil {
				parts[i] = jsText(part)
			}
		}
		return strings.Join(parts, ",")
	}
	return "[object Object]"
}

// quoteJSON is a string as JSON.stringify writes it: no HTML escaping.
func quoteJSON(text string) string {
	var out bytes.Buffer
	encoder := json.NewEncoder(&out)
	encoder.SetEscapeHTML(false)
	_ = encoder.Encode(text)
	return strings.TrimSuffix(out.String(), "\n")
}

// CanonicalJSON is JSON with object keys sorted and numbers written as JavaScript writes them: how two values are
// compared (a prerequisite's, a vector's). Two values that are equal give the same text, whatever their keys' order.
func CanonicalJSON(value any) string {
	if number, ok := toNumber(value); ok {
		if math.IsNaN(number) || math.IsInf(number, 0) {
			return "null"
		}
		return JSString(number)
	}
	switch it := value.(type) {
	case nil:
		return "null"
	case bool:
		return strconv.FormatBool(it)
	case string:
		return quoteJSON(it)
	case []any:
		parts := make([]string, len(it))
		for i, part := range it {
			parts[i] = CanonicalJSON(part)
		}
		return "[" + strings.Join(parts, ",") + "]"
	case map[string]any:
		keys := make([]string, 0, len(it))
		for key := range it {
			keys = append(keys, key)
		}
		sort.Strings(keys)
		parts := make([]string, len(keys))
		for i, key := range keys {
			parts[i] = quoteJSON(key) + ":" + CanonicalJSON(it[key])
		}
		return "{" + strings.Join(parts, ",") + "}"
	}
	// Anything else (a struct, a typed slice or map): as encoding/json writes it, then canonical.
	data, err := json.Marshal(value)
	if err != nil {
		return "null"
	}
	var decoded any
	if json.Unmarshal(data, &decoded) != nil {
		return "null"
	}
	return CanonicalJSON(decoded)
}
