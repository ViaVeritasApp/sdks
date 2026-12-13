package viaveritas

// The engine: how a feature's value is decided, a line-for-line port of the API's (src/endpoints/experiments/engine/)
// and of the JS SDK's. spec/engine.md says what it does; spec/test-vectors/experiments.json proves it.

import (
	"encoding/json"
	"math"
	"regexp"
	"strconv"
	"strings"
	"unicode/utf16"
)

// CoverageScale is how shares are counted: hundredths of a percent, as buckets of 0–9999.
const CoverageScale = 10_000

// RulesetFormat is the only ruleset format this SDK reads; it refuses another and keeps the ruleset it holds.
const RulesetFormat = 2

// Murmur3 is MurmurHash3 x86 32-bit of the text's UTF-8 bytes, unsigned: the hash every SDK buckets devices with.
func Murmur3(input string, seed uint32) uint32 {
	const c1, c2 = 0xcc9e2d51, 0x1b873593
	data := []byte(input)
	length := len(data)
	blocks := length &^ 3
	h := seed

	for i := 0; i < blocks; i += 4 {
		k := uint32(data[i]) | uint32(data[i+1])<<8 | uint32(data[i+2])<<16 | uint32(data[i+3])<<24
		k *= c1
		k = k<<15 | k>>17
		k *= c2
		h ^= k
		h = h<<13 | h>>19
		h = h*5 + 0xe6546b64
	}

	if rest := length & 3; rest != 0 {
		var k uint32
		if rest == 3 {
			k ^= uint32(data[blocks+2]) << 16
		}
		if rest >= 2 {
			k ^= uint32(data[blocks+1]) << 8
		}
		k ^= uint32(data[blocks])
		k *= c1
		k = k<<15 | k>>17
		k *= c2
		h ^= k
	}

	h ^= uint32(length)
	h ^= h >> 16
	h *= 0x85ebca6b
	h ^= h >> 13
	h *= 0xc2b2ae35
	h ^= h >> 16
	return h
}

// Bucket is where an id falls for a salt, 0 to 9999: inside a share c when below c.
func Bucket(salt, id string) int {
	return int(Murmur3(salt+":"+id, 0) % CoverageScale)
}

var (
	versionPart = regexp.MustCompile(`^\d{1,9}$`)
	preRelease  = regexp.MustCompile(`^[0-9A-Za-z-]+$`)
	digitsOnly  = regexp.MustCompile(`^\d+$`)
)

type version struct {
	main []int
	pre  []string
}

const maxVersionLength = 256

func parseVersion(input string) (version, bool) {
	if textLength(input) > maxVersionLength {
		return version{}, false
	}
	text := strings.TrimSpace(input)
	if strings.HasPrefix(text, "v") || strings.HasPrefix(text, "V") {
		text = text[1:]
	}
	text = strings.SplitN(text, "+", 2)[0]
	mainText, preText, _ := strings.Cut(text, "-")

	var parsed version
	for _, part := range strings.Split(mainText, ".") {
		if !versionPart.MatchString(part) {
			return version{}, false
		}
		number, _ := strconv.Atoi(part)
		parsed.main = append(parsed.main, number)
	}
	if preText != "" {
		parsed.pre = strings.Split(preText, ".")
		for _, part := range parsed.pre {
			if !preRelease.MatchString(part) {
				return version{}, false
			}
		}
	}
	return parsed, true
}

// CompareVersions says how two versions compare (-1, 0, 1), semver's way with any number of parts (2.1 is 2.1.0), a
// leading v allowed and build metadata ignored; ok is false when either isn't a version.
func CompareVersions(a, b string) (order int, ok bool) {
	x, okX := parseVersion(a)
	y, okY := parseVersion(b)
	if !okX || !okY {
		return 0, false
	}

	for i := 0; i < max(len(x.main), len(y.main)); i++ {
		var p, q int
		if i < len(x.main) {
			p = x.main[i]
		}
		if i < len(y.main) {
			q = y.main[i]
		}
		if p != q {
			return sign(float64(p - q)), true
		}
	}

	if len(x.pre) == 0 || len(y.pre) == 0 {
		switch {
		case len(x.pre) == len(y.pre):
			return 0, true
		case len(x.pre) > 0:
			return -1, true
		default:
			return 1, true
		}
	}
	for i := 0; i < max(len(x.pre), len(y.pre)); i++ {
		if i >= len(x.pre) {
			return -1, true
		}
		if i >= len(y.pre) {
			return 1, true
		}
		p, q := x.pre[i], y.pre[i]
		pn, qn := digitsOnly.MatchString(p), digitsOnly.MatchString(q)
		switch {
		case pn && qn:
			if diff := compareDigits(p, q); diff != 0 {
				return diff, true
			}
		case pn != qn:
			if pn {
				return -1, true
			}
			return 1, true
		case p != q:
			if p < q {
				return -1, true
			}
			return 1, true
		}
	}
	return 0, true
}

// compareDigits compares two runs of digits exactly, however many: a number's parse would round long ones together.
func compareDigits(a, b string) int {
	x := strings.TrimLeft(a, "0")
	y := strings.TrimLeft(b, "0")
	switch {
	case len(x) != len(y):
		return sign(float64(len(x) - len(y)))
	case x == y:
		return 0
	case x < y:
		return -1
	}
	return 1
}

func sign(number float64) int {
	switch {
	case number > 0:
		return 1
	case number < 0:
		return -1
	}
	return 0
}

// A Node is an audience: a condition on an attribute, a test of a segment, or a group of nodes that all, any or none
// must hold. A nil node is everyone.
type Node struct {
	// All holds when every one of its nodes holds.
	All []*Node
	// Any holds when one of its nodes holds.
	Any []*Node
	// Not holds when its node doesn't.
	Not *Node
	// Attribute is the attribute a condition compares (country, app_version, the app's own).
	Attribute string
	// Operator is how: eq, neq, in, nin, contains, starts_with, ends_with, gt, gte, lt, lte, exists; or in_segment and
	// nin_segment for a segment test.
	Operator string
	// Value is what the attribute is compared with: text, a number, yes or no, or a list for in and nin.
	Value any
	// SegmentID is the segment a segment test names, by its id in [Ruleset.Segments].
	SegmentID string

	kind string
}

func (n *Node) which() string {
	switch {
	case n.kind != "":
		return n.kind
	case n.All != nil:
		return "all"
	case n.Any != nil:
		return "any"
	case n.Not != nil:
		return "not"
	case n.SegmentID != "":
		return "segment"
	}
	return "attribute"
}

// UnmarshalJSON reads a node as the API writes it: {"all": […]}, {"any": […]}, {"not": node}, {"operator",
// "segment_id"} or {"attribute", "operator", "value"}.
func (n *Node) UnmarshalJSON(data []byte) error {
	var raw map[string]json.RawMessage
	if err := json.Unmarshal(data, &raw); err != nil {
		return err
	}
	*n = Node{}
	read := func(name string, into any) error {
		if value, ok := raw[name]; ok {
			return json.Unmarshal(value, into)
		}
		return nil
	}
	switch {
	case raw["all"] != nil:
		n.kind = "all"
		return read("all", &n.All)
	case raw["any"] != nil:
		n.kind = "any"
		return read("any", &n.Any)
	case raw["not"] != nil:
		n.kind = "not"
		return read("not", &n.Not)
	case raw["segment_id"] != nil:
		n.kind = "segment"
		if err := read("segment_id", &n.SegmentID); err != nil {
			return err
		}
		return read("operator", &n.Operator)
	}
	n.kind = "attribute"
	if err := read("attribute", &n.Attribute); err != nil {
		return err
	}
	if err := read("operator", &n.Operator); err != nil {
		return err
	}
	return read("value", &n.Value)
}

// MarshalJSON writes a node as the API reads it.
func (n Node) MarshalJSON() ([]byte, error) {
	switch n.which() {
	case "all":
		return json.Marshal(map[string]any{"all": n.All})
	case "any":
		return json.Marshal(map[string]any{"any": n.Any})
	case "not":
		return json.Marshal(map[string]any{"not": n.Not})
	case "segment":
		return json.Marshal(map[string]any{"operator": n.Operator, "segment_id": n.SegmentID})
	}
	out := map[string]any{"attribute": n.Attribute, "operator": n.Operator}
	if n.Value != nil {
		out["value"] = n.Value
	}
	return json.Marshal(out)
}

// A RulesetExperiment is a running experiment: a device it takes (out of the holdout, in its layer slice or under its
// traffic) gets the variant its second hash falls in.
type RulesetExperiment struct {
	// ID is the experiment's id, which its exposures name.
	ID string `json:"id"`
	// Salt is what its buckets are hashed with.
	Salt string `json:"salt"`
	// Traffic is the share of devices it takes, in hundredths of a percent (0–10000).
	Traffic float64 `json:"traffic"`
	// Variants are its variants, each with its value and its weight in hundredths of a percent.
	Variants []RulesetVariant `json:"variants"`
	// Layer is the slice of a layer it runs in, [From, To) of 0–10000, so experiments in one layer never share a device.
	Layer *RulesetLayer `json:"layer,omitempty"`
}

// A RulesetVariant is one of an experiment's variants.
type RulesetVariant struct {
	Key    string  `json:"key"`
	Value  any     `json:"value"`
	Weight float64 `json:"weight"`
}

// A RulesetLayer is an experiment's slice of its layer.
type RulesetLayer struct {
	Salt string  `json:"salt"`
	From float64 `json:"from"`
	To   float64 `json:"to"`
}

// A RulesetRule is one of a feature's rules, tried in order: the first that takes the device decides its value.
type RulesetRule struct {
	// ID is the rule's id, which an evaluation names as rule_id.
	ID string `json:"id"`
	// Type is what the rule does: force gives its value, rollout gives it to a share of devices, experiment assigns a
	// variant.
	Type string `json:"type"`
	// Conditions are who the rule is for; nil for everyone.
	Conditions *Node `json:"conditions"`
	// Value is the value a force or rollout rule gives.
	Value any `json:"value,omitempty"`
	// Coverage is a rollout's share of devices, in hundredths of a percent (0–10000).
	Coverage float64 `json:"coverage,omitempty"`
	// Salt is what a rollout's buckets are hashed with.
	Salt string `json:"salt,omitempty"`
	// BucketBy is the attribute devices are counted by; device_id when empty (user_id keeps a user's devices together).
	BucketBy string `json:"bucket_by,omitempty"`
	// Experiment is an experiment rule's experiment.
	Experiment *RulesetExperiment `json:"experiment,omitempty"`
}

// A RulesetFeature is one feature as the rules hold it.
type RulesetFeature struct {
	// Type is the type its values are of: boolean, string, number or json.
	Type string `json:"type"`
	// Default is its value when it is off, a prerequisite fails, or no rule takes the device.
	Default any `json:"default"`
	// Enabled is its kill switch: off, every device gets the default.
	Enabled bool `json:"enabled"`
	// Prerequisites are other features that must have the given values first.
	Prerequisites []RulesetPrerequisite `json:"prerequisites"`
	// Rules are its rules, in order.
	Rules []RulesetRule `json:"rules"`
}

// A RulesetPrerequisite is a feature that must have a value before another is served.
type RulesetPrerequisite struct {
	Key   string `json:"key"`
	Value any    `json:"value"`
}

// A Ruleset is everything one app's environment serves, as GET experiments/v1/config hands it to a server key (format
// 2): features by key, segments by id, and the values test devices are forced to, by device id.
type Ruleset struct {
	// Format is the ruleset's format: [RulesetFormat].
	Format int `json:"format"`
	// AppID is the app's id.
	AppID string `json:"app_id"`
	// Environment is the app's environment the key serves.
	Environment RulesetEnvironment `json:"environment"`
	// Attributes are every attribute the rules may read, by name, with the type it is compared as: string, number,
	// boolean or version.
	Attributes map[string]string `json:"attributes"`
	// Features are every feature, by key.
	Features map[string]*RulesetFeature `json:"features"`
	// Segments are every segment's conditions, by id.
	Segments map[string]*Node `json:"segments"`
	// Overrides are the values test devices are forced to: by device id, then by feature key.
	Overrides map[string]map[string]any `json:"overrides"`
	// Holdout is the share of devices held out of every experiment, or nil.
	Holdout *RulesetHoldout `json:"holdout"`
}

// A RulesetEnvironment is one of the app's environments, of kind production or development.
type RulesetEnvironment struct {
	ID   string `json:"id"`
	Name string `json:"name"`
	Kind string `json:"kind"`
}

// A RulesetHoldout is the share of an environment's devices kept out of every experiment.
type RulesetHoldout struct {
	Salt     string  `json:"salt"`
	Coverage float64 `json:"coverage"`
}

// Why a feature has the value it has.
const (
	// ReasonUnknown: the ruleset doesn't serve the feature; the app keeps the fallback its code holds.
	ReasonUnknown = "unknown"
	// ReasonOverride: a test device's forced value.
	ReasonOverride = "override"
	// ReasonDisabled: the feature is off (its kill switch); the default.
	ReasonDisabled = "disabled"
	// ReasonPrerequisite: a prerequisite doesn't hold; the default.
	ReasonPrerequisite = "prerequisite"
	// ReasonForce: a force rule's value.
	ReasonForce = "force"
	// ReasonRollout: a rollout's value, the device inside its share.
	ReasonRollout = "rollout"
	// ReasonExperiment: an experiment's variant.
	ReasonExperiment = "experiment"
	// ReasonDefault: no rule took the device; the default.
	ReasonDefault = "default"
	// ReasonQuota: the device came after the month's allowance of devices ran out; the default.
	ReasonQuota = "quota"
)

// An Evaluation is a feature's value for a device and why. An experiment's names the experiment and the variant,
// which the device's exposure sends back.
type Evaluation struct {
	Value        any    `json:"value"`
	Reason       string `json:"reason"`
	RuleID       string `json:"rule_id,omitempty"`
	ExperimentID string `json:"experiment_id,omitempty"`
	Variant      string `json:"variant,omitempty"`
}

// The longest text a context takes: a value an app passes beyond it is absent here as on the API.
const maxText = 1024

// attributeValue is an attribute as its type reads it: a string, a float64 or a bool; ok is false when it is missing,
// empty, too long, or not of that type.
func attributeValue(kind string, raw any) (any, bool) {
	if text, isText := raw.(string); raw == nil || isText && (text == "" || textLength(text) > maxText) {
		return nil, false
	}
	switch kind {
	case "number":
		number, ok := toNumber(raw)
		if !ok {
			text, isText := raw.(string)
			if !isText {
				return nil, false
			}
			number = JSNumber(text)
		}
		if math.IsNaN(number) || math.IsInf(number, 0) {
			return nil, false
		}
		return number, true
	case "boolean":
		switch raw {
		case true, "true":
			return true, true
		case false, "false":
			return false, true
		}
		return nil, false
	case "string", "version":
		if _, isText := raw.(string); isText {
			return raw, true
		}
		if _, isBool := raw.(bool); isBool {
			return jsText(raw), true
		}
		if _, isNumber := toNumber(raw); isNumber {
			return jsText(raw), true
		}
	}
	return nil, false
}

func compareAttribute(kind string, actual, expected any) (int, bool) {
	if kind == "version" {
		text, ok := expected.(string)
		if !ok {
			return 0, false
		}
		return CompareVersions(actual.(string), text)
	}
	other, ok := attributeValue(kind, expected)
	if !ok {
		return 0, false
	}
	if kind == "number" {
		diff := actual.(float64) - other.(float64)
		if math.IsNaN(diff) {
			return 0, false
		}
		return sign(diff), true
	}
	if actual == other {
		return 0, true
	}
	return 0, false
}

func equalAttribute(kind string, actual, expected any) bool {
	order, ok := compareAttribute(kind, actual, expected)
	return ok && order == 0
}

// Matches says whether the context is in the node's audience. A comparison with an attribute the device didn't send
// never holds (neq included); exists is how to ask for one, and not for its absence.
func Matches(node *Node, context map[string]any, ruleset *Ruleset) bool {
	result, decided := match(node, context, ruleset, 0)
	return decided && result
}

// match answers decided false for a node deeper than 8 levels, which fails the whole condition, so not and nin_segment
// can't turn it around.
func match(node *Node, context map[string]any, ruleset *Ruleset, depth int) (result bool, decided bool) {
	if node == nil {
		return true, true
	}
	if depth > 8 {
		return false, false
	}

	switch node.which() {
	case "all":
		for _, it := range node.All {
			if result, decided := match(it, context, ruleset, depth+1); !decided || !result {
				return result, decided
			}
		}
		return true, true
	case "any":
		for _, it := range node.Any {
			if result, decided := match(it, context, ruleset, depth+1); !decided || result {
				return result, decided
			}
		}
		return false, true
	case "not":
		result, decided := match(node.Not, context, ruleset, depth+1)
		if !decided {
			return false, false
		}
		return !result, true
	case "segment":
		segment, ok := ruleset.Segments[node.SegmentID]
		if !ok || segment == nil {
			return false, true
		}
		inside, decided := match(segment, context, ruleset, depth+1)
		if !decided {
			return false, false
		}
		if node.Operator == "in_segment" {
			return inside, true
		}
		return !inside, true
	}

	return matchAttribute(node, context, ruleset), true
}

func matchAttribute(node *Node, context map[string]any, ruleset *Ruleset) bool {
	kind, known := ruleset.Attributes[node.Attribute]
	actual, present := attributeValue(kind, context[node.Attribute])
	if node.Operator == "exists" {
		return present
	}
	if !present || !known {
		return false
	}

	expected := node.Value
	switch node.Operator {
	case "eq":
		return equalAttribute(kind, actual, expected)
	case "neq":
		return !equalAttribute(kind, actual, expected)
	case "in", "nin":
		list, ok := expected.([]any)
		if !ok {
			return false
		}
		found := false
		for _, it := range list {
			if equalAttribute(kind, actual, it) {
				found = true
				break
			}
		}
		return found == (node.Operator == "in")
	case "contains", "starts_with", "ends_with":
		text, ok := expected.(string)
		if kind != "string" || !ok {
			return false
		}
		switch node.Operator {
		case "contains":
			return strings.Contains(actual.(string), text)
		case "starts_with":
			return strings.HasPrefix(actual.(string), text)
		}
		return strings.HasSuffix(actual.(string), text)
	case "gt", "gte", "lt", "lte":
		if kind != "number" && kind != "version" {
			return false
		}
		order, ok := compareAttribute(kind, actual, expected)
		if !ok {
			return false
		}
		switch node.Operator {
		case "gt":
			return order > 0
		case "gte":
			return order >= 0
		case "lt":
			return order < 0
		}
		return order <= 0
	}
	return false
}

// EvaluateFeature is a feature's value for a device: a test device's forced value, else the default while the
// feature is off or a prerequisite fails, else the first rule that takes the device, else the default. A feature the
// ruleset doesn't serve is unknown, nil: the app keeps the fallback its code holds.
func EvaluateFeature(ruleset *Ruleset, key string, context map[string]any) Evaluation {
	return evaluateFeature(ruleset, key, context, map[string]*Evaluation{})
}

// evaluateFeature works each feature out once per evaluation: known holds what this device was already given, nil
// while a feature is being worked out, so one that asks for itself is never met.
func evaluateFeature(ruleset *Ruleset, key string, context map[string]any, known map[string]*Evaluation) Evaluation {
	if given := known[key]; given != nil {
		return *given
	}

	known[key] = nil
	evaluation := evaluate(ruleset, key, context, known)
	known[key] = &evaluation
	return evaluation
}

func evaluate(ruleset *Ruleset, key string, context map[string]any, known map[string]*Evaluation) Evaluation {
	feature, ok := ruleset.Features[key]
	if !ok || feature == nil {
		return Evaluation{Reason: ReasonUnknown}
	}

	if deviceID, isText := context["device_id"].(string); isText {
		if value, forced := ruleset.Overrides[deviceID][key]; forced {
			return Evaluation{Value: value, Reason: ReasonOverride}
		}
	}

	if !feature.Enabled {
		return Evaluation{Value: feature.Default, Reason: ReasonDisabled}
	}

	for _, prerequisite := range feature.Prerequisites {
		given, seen := known[prerequisite.Key]
		met := !(seen && given == nil) &&
			CanonicalJSON(evaluateFeature(ruleset, prerequisite.Key, context, known).Value) == CanonicalJSON(prerequisite.Value)
		if !met {
			return Evaluation{Value: feature.Default, Reason: ReasonPrerequisite}
		}
	}

	for _, rule := range feature.Rules {
		if !Matches(rule.Conditions, context, ruleset) {
			continue
		}
		if rule.Type == "force" {
			return Evaluation{Value: rule.Value, Reason: ReasonForce, RuleID: rule.ID}
		}

		by := rule.BucketBy
		if by == "" {
			by = "device_id"
		}
		raw := context[by]
		if !isScalar(raw) || raw == "" {
			continue
		}
		id := jsText(raw)

		if rule.Type == "rollout" {
			if float64(Bucket(rule.Salt, id)) < rule.Coverage {
				return Evaluation{Value: rule.Value, Reason: ReasonRollout, RuleID: rule.ID}
			}
			continue
		}

		if rule.Experiment == nil {
			continue
		}
		if variant := AssignVariant(ruleset, rule.Experiment, id); variant != nil {
			return Evaluation{Value: variant.Value, Reason: ReasonExperiment, RuleID: rule.ID, ExperimentID: rule.Experiment.ID, Variant: variant.Key}
		}
	}

	return Evaluation{Value: feature.Default, Reason: ReasonDefault}
}

// isScalar says whether a value is text, a number or yes or no.
func isScalar(value any) bool {
	switch value.(type) {
	case string, bool:
		return true
	}
	_, isNumber := toNumber(value)
	return isNumber
}

// AssignVariant is the variant a device gets, or nil when the experiment doesn't take it: held out, outside its layer
// slice, or above its traffic. The variant comes from a second hash, so changing the traffic never moves a device to
// another variant.
func AssignVariant(ruleset *Ruleset, experiment *RulesetExperiment, id string) *RulesetVariant {
	if ruleset.Holdout != nil && float64(Bucket(ruleset.Holdout.Salt, id)) < ruleset.Holdout.Coverage {
		return nil
	}

	if experiment.Layer != nil {
		slot := float64(Bucket(experiment.Layer.Salt, id))
		if slot < experiment.Layer.From || slot >= experiment.Layer.To {
			return nil
		}
	} else if float64(Bucket(experiment.Salt, id)) >= experiment.Traffic {
		return nil
	}

	if len(experiment.Variants) == 0 {
		return nil
	}
	point := float64(Bucket(experiment.Salt+":variant", id))
	reached := 0.0
	for i := range experiment.Variants {
		reached += experiment.Variants[i].Weight
		if point < reached {
			return &experiment.Variants[i]
		}
	}
	return &experiment.Variants[len(experiment.Variants)-1]
}

// EvaluateAll is every feature the ruleset serves, for one device.
func EvaluateAll(ruleset *Ruleset, context map[string]any) map[string]Evaluation {
	out := make(map[string]Evaluation, len(ruleset.Features))
	known := map[string]*Evaluation{}
	for key := range ruleset.Features {
		out[key] = evaluateFeature(ruleset, key, context, known)
	}
	return out
}

// textLength is a text's length as JavaScript counts it (UTF-16 code units), which the API's limits are in.
func textLength(text string) int {
	length := 0
	for _, r := range text {
		if utf16.IsSurrogate(r) || r >= 0x10000 {
			length += 2
		} else {
			length++
		}
	}
	return length
}
