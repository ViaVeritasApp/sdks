package viaveritas_test

import (
	"fmt"

	"github.com/ViaVeritasApp/sdks/go/viaveritas"
)

func ExampleParseKey() {
	kind, environment, ok := viaveritas.ParseKey("vvsk_live_abc")
	fmt.Println(kind, environment, ok)
	// Output: server production true
}

func ExampleEvaluateFeature() {
	ruleset := &viaveritas.Ruleset{
		Format:     viaveritas.RulesetFormat,
		Attributes: map[string]string{"country": "string"},
		Features: map[string]*viaveritas.RulesetFeature{
			"new-checkout": {
				Type: "boolean", Default: false, Enabled: true,
				Rules: []viaveritas.RulesetRule{{
					ID: "r1", Type: "force", Value: true,
					Conditions: &viaveritas.Node{Attribute: "country", Operator: "in", Value: []any{"GR", "CY"}},
				}},
			},
		},
	}
	fmt.Println(viaveritas.EvaluateFeature(ruleset, "new-checkout", viaveritas.Attributes{"device_id": "d1", "country": "GR"}))
	fmt.Println(viaveritas.EvaluateFeature(ruleset, "new-checkout", viaveritas.Attributes{"device_id": "d2", "country": "FR"}))
	// Output:
	// {true force r1  }
	// {false default   }
}

func ExampleJSString() {
	fmt.Println(viaveritas.JSString(5), viaveritas.JSString(0.1), viaveritas.JSString(1e21))
	// Output: 5 0.1 1e+21
}
