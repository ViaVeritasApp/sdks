package viaveritas

import (
	"encoding/json"
	"fmt"
	"math"
	"strings"
	"testing"
	"time"
)

func readRuleset(t *testing.T, value map[string]any) *Ruleset {
	t.Helper()
	data, err := json.Marshal(value)
	if err != nil {
		t.Fatal(err)
	}
	var ruleset Ruleset
	if err := json.Unmarshal(data, &ruleset); err != nil {
		t.Fatal(err)
	}
	return &ruleset
}

func feature(rules []any, prerequisites []any) map[string]any {
	return map[string]any{"type": "boolean", "default": false, "enabled": true, "prerequisites": prerequisites, "rules": rules}
}

func force(id string, conditions any) map[string]any {
	return map[string]any{"id": id, "type": "force", "conditions": conditions, "value": true}
}

func TestPrerequisitesAreWorkedOutOncePerEvaluation(t *testing.T) {
	const layers = 40
	features := map[string]any{}
	for layer := 0; layer < layers; layer++ {
		for _, side := range []string{"a", "b"} {
			var prerequisites []any
			if layer+1 < layers {
				for _, next := range []string{"a", "b"} {
					prerequisites = append(prerequisites, map[string]any{"key": fmt.Sprintf("%s%d", next, layer+1), "value": true})
				}
			}
			features[fmt.Sprintf("%s%d", side, layer)] = feature([]any{force("r", nil)}, prerequisites)
		}
	}
	ruleset := readRuleset(t, map[string]any{"format": 2, "attributes": map[string]any{}, "features": features, "segments": map[string]any{}, "overrides": map[string]any{}})

	started := time.Now()
	if got := EvaluateFeature(ruleset, "a0", map[string]any{"device_id": "d1"}); got.Reason != ReasonForce {
		t.Errorf("a0: %+v", got)
	}
	all := EvaluateAll(ruleset, map[string]any{"device_id": "d1"})
	if len(all) != 2*layers || all["b0"].Reason != ReasonForce {
		t.Errorf("EvaluateAll: %d features, b0 %+v", len(all), all["b0"])
	}
	if elapsed := time.Since(started); elapsed > 2*time.Second {
		t.Errorf("40 layers took %v", elapsed)
	}
}

func TestAFeatureThatAsksForItselfIsNeverMet(t *testing.T) {
	ruleset := readRuleset(t, map[string]any{"format": 2, "attributes": map[string]any{}, "segments": map[string]any{}, "overrides": map[string]any{}, "features": map[string]any{
		"a": feature([]any{force("r", nil)}, []any{map[string]any{"key": "b", "value": true}}),
		"b": feature([]any{force("r", nil)}, []any{map[string]any{"key": "a", "value": true}}),
		"c": feature([]any{force("r", nil)}, []any{map[string]any{"key": "c", "value": true}}),
	}})
	for _, key := range []string{"a", "b", "c"} {
		if got := EvaluateFeature(ruleset, key, map[string]any{"device_id": "d1"}); got.Reason != ReasonPrerequisite {
			t.Errorf("%s: %+v", key, got)
		}
	}
}

func nested(levels int, inner map[string]any) map[string]any {
	node := inner
	for i := 0; i < levels; i++ {
		node = map[string]any{"all": []any{node}}
	}
	return node
}

func TestANodeTooDeepFailsTheWholeCondition(t *testing.T) {
	plan := map[string]any{"attribute": "plan", "operator": "exists"}
	never := map[string]any{"attribute": "plan", "operator": "eq", "value": "none"}
	deep := nested(9, plan)
	ruleset := readRuleset(t, map[string]any{"format": 2, "attributes": map[string]any{"plan": "string"}, "features": map[string]any{}, "overrides": map[string]any{},
		"segments": map[string]any{"deep": deep, "shallow": plan}})
	context := map[string]any{"device_id": "d1", "plan": "pro"}
	node := func(value map[string]any) *Node {
		data, _ := json.Marshal(value)
		var out Node
		if err := json.Unmarshal(data, &out); err != nil {
			t.Fatal(err)
		}
		return &out
	}

	cases := []struct {
		name string
		node map[string]any
		want bool
	}{
		{"8 levels hold", nested(8, plan), true},
		{"9 levels fail", deep, false},
		{"not keeps too deep", map[string]any{"not": deep}, false},
		{"nin_segment keeps too deep", map[string]any{"operator": "nin_segment", "segment_id": "deep"}, false},
		{"in_segment of a shallow one", map[string]any{"operator": "in_segment", "segment_id": "shallow"}, true},
		{"any stops at the first that holds", map[string]any{"any": []any{plan, deep}}, true},
		{"any reaches too deep first", map[string]any{"any": []any{deep, plan}}, false},
		{"all stops at the first that doesn't hold", map[string]any{"not": map[string]any{"all": []any{never, deep}}}, true},
		{"not of all reaching too deep", map[string]any{"not": map[string]any{"all": []any{plan, deep}}}, false},
	}
	for _, it := range cases {
		if got := Matches(node(it.node), context, ruleset); got != it.want {
			t.Errorf("%s: %v, want %v", it.name, got, it.want)
		}
	}
}

func TestOnlyTextANumberOrYesOrNoBucketsADevice(t *testing.T) {
	rollout := map[string]any{"id": "r", "type": "rollout", "conditions": nil, "value": true, "coverage": 10000, "salt": "s", "bucket_by": "account"}
	ruleset := readRuleset(t, map[string]any{"format": 2, "attributes": map[string]any{}, "segments": map[string]any{}, "overrides": map[string]any{},
		"features": map[string]any{"f": feature([]any{rollout}, nil)}})
	for _, id := range []any{"a1", 5.0, 5, true} {
		if got := EvaluateFeature(ruleset, "f", map[string]any{"device_id": "d1", "account": id}); got.Reason != ReasonRollout {
			t.Errorf("%#v: %+v", id, got)
		}
	}
	for _, id := range []any{nil, "", []any{"a"}, map[string]any{"a": 1}, struct{}{}} {
		if got := EvaluateFeature(ruleset, "f", map[string]any{"device_id": "d1", "account": id}); got.Reason != ReasonDefault {
			t.Errorf("%#v: %+v", id, got)
		}
	}
}

func TestAttributeTextOver1024CharactersIsAbsent(t *testing.T) {
	ruleset := &Ruleset{Attributes: map[string]string{"name": "string", "count": "number"}}
	condition := &Node{Attribute: "name", Operator: "exists"}
	for text, want := range map[string]bool{
		strings.Repeat("x", 1024):      true,
		strings.Repeat("x", 1025):      false,
		strings.Repeat("😀", 512):       true,
		strings.Repeat("😀", 512) + "x": false,
	} {
		if got := Matches(condition, map[string]any{"name": text}, ruleset); got != want {
			t.Errorf("%d bytes: %v, want %v", len(text), got, want)
		}
	}
	number := &Node{Attribute: "count", Operator: "gte", Value: 1.0}
	if Matches(number, map[string]any{"count": strings.Repeat(" ", 1100) + "5"}, ruleset) {
		t.Error("a long text read as a number")
	}
}

func TestVersionsAreBoundedAndComparedExactly(t *testing.T) {
	long := "1.0.0-" + strings.Repeat("a", 251)
	cases := []struct {
		a, b string
		want int
		ok   bool
	}{
		{long, "1.0.0", 0, false},
		{long[:256], "1.0.0", -1, true},
		{"1.0.0-rc." + strings.Repeat("9", 400), "1.0.0", 0, false},
		{"1.0.0-rc." + strings.Repeat("9", 40), "1.0.0-rc." + strings.Repeat("9", 39) + "8", 1, true},
		{"1.0.0-rc.0010", "1.0.0-rc.9", 1, true},
		{"1.0.0-rc.000", "1.0.0-rc.0", 0, true},
		{"１.0.0", "1.0.0", 0, false},
		{"1́.0", "1.0", 0, false},
		{"1.0.0-rc.١", "1.0.0-rc.1", 0, false},
	}
	for _, it := range cases {
		order, ok := CompareVersions(it.a, it.b)
		if ok != it.ok || order != it.want {
			t.Errorf("CompareVersions(%.20q, %.20q) = %d, %v, want %d, %v", it.a, it.b, order, ok, it.want, it.ok)
		}
	}
}

func TestJSNumberReadsNoTextOver1024Characters(t *testing.T) {
	if got := JSNumber(strings.Repeat("1", 1024)); !math.IsInf(got, 1) {
		t.Errorf("1024 digits: %v", got)
	}
	for _, text := range []string{strings.Repeat("1", 1025), "0x" + strings.Repeat("f", 1023), "0o" + strings.Repeat("7", 100_000), strings.Repeat(" ", 1020) + "12345"} {
		if got := JSNumber(text); !math.IsNaN(got) {
			t.Errorf("JSNumber(%.12q…) = %v, want NaN", text, got)
		}
	}
	started := time.Now()
	JSNumber(strings.Repeat("1", 5_000_000) + "x")
	if elapsed := time.Since(started); elapsed > time.Second {
		t.Errorf("a long text took %v", elapsed)
	}
}
