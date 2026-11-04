package viaveritas

import (
	"encoding/json"
	"os"
	"testing"
)

// The vectors every SDK and the API run (spec/test-vectors/experiments.json): any difference fails.

type vectors struct {
	Format  int `json:"format"`
	Murmur3 []struct {
		Input string `json:"input"`
		Seed  uint32 `json:"seed"`
		Hash  uint32 `json:"hash"`
	} `json:"murmur3"`
	Bucket []struct {
		Salt   string `json:"salt"`
		ID     string `json:"id"`
		Bucket int    `json:"bucket"`
	} `json:"bucket"`
	Versions []struct {
		A       string `json:"a"`
		B       string `json:"b"`
		Compare *int   `json:"compare"`
	} `json:"versions"`
	Evaluate struct {
		Ruleset Ruleset `json:"ruleset"`
		Cases   []struct {
			Name    string         `json:"name"`
			Feature string         `json:"feature"`
			Context map[string]any `json:"context"`
			Value   any            `json:"value"`
			Reason  string         `json:"reason"`
			RuleID  string         `json:"rule_id"`
		} `json:"cases"`
	} `json:"evaluate"`
}

func readVectors(t *testing.T) vectors {
	t.Helper()
	data, err := os.ReadFile("../../spec/test-vectors/experiments.json")
	if err != nil {
		// Outside the repository (the module as an app downloads it, under `go test all`) there are none to run.
		if os.IsNotExist(err) && os.Getenv("CI") == "" {
			t.Skip("the vectors are the repository's spec/test-vectors/experiments.json")
		}
		t.Fatalf("the vectors are the repository's spec/test-vectors/experiments.json: %v", err)
	}
	var out vectors
	if err := json.Unmarshal(data, &out); err != nil {
		t.Fatal(err)
	}
	return out
}

func TestVectorsAreTheFormatThisSDKReads(t *testing.T) {
	if format := readVectors(t).Format; format != 1 {
		t.Fatalf("format %d", format)
	}
}

func TestVectorsMurmur3(t *testing.T) {
	cases := readVectors(t).Murmur3
	if len(cases) == 0 {
		t.Fatal("no cases")
	}
	for _, it := range cases {
		if got := Murmur3(it.Input, it.Seed); got != it.Hash {
			t.Errorf("Murmur3(%q, %d) = %d, want %d", it.Input, it.Seed, got, it.Hash)
		}
	}
}

func TestVectorsBucket(t *testing.T) {
	for _, it := range readVectors(t).Bucket {
		if got := Bucket(it.Salt, it.ID); got != it.Bucket {
			t.Errorf("Bucket(%q, %q) = %d, want %d", it.Salt, it.ID, got, it.Bucket)
		}
	}
}

func TestVectorsVersions(t *testing.T) {
	for _, it := range readVectors(t).Versions {
		order, ok := CompareVersions(it.A, it.B)
		switch {
		case it.Compare == nil && ok:
			t.Errorf("CompareVersions(%q, %q) = %d, want none", it.A, it.B, order)
		case it.Compare != nil && (!ok || order != *it.Compare):
			t.Errorf("CompareVersions(%q, %q) = %d, %v, want %d", it.A, it.B, order, ok, *it.Compare)
		}
	}
}

func TestVectorsEvaluate(t *testing.T) {
	evaluate := readVectors(t).Evaluate
	if len(evaluate.Cases) == 0 {
		t.Fatal("no cases")
	}
	for _, it := range evaluate.Cases {
		result := EvaluateFeature(&evaluate.Ruleset, it.Feature, it.Context)
		want := map[string]any{"value": it.Value, "reason": it.Reason}
		got := map[string]any{"value": result.Value, "reason": result.Reason}
		if it.RuleID != "" {
			want["rule_id"] = it.RuleID
		}
		if result.RuleID != "" {
			got["rule_id"] = result.RuleID
		}
		if CanonicalJSON(got) != CanonicalJSON(want) {
			t.Errorf("%s: %s, want %s", it.Name, CanonicalJSON(got), CanonicalJSON(want))
		}
	}
}
