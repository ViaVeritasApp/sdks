package viaveritas

import (
	"context"
	"net/http"
	"reflect"
	"strings"
	"sync"
	"testing"
	"time"
)

const (
	serverKey  = "vvsk_live_abcdefghijklmnopqrstuvwxyz0123456789abcd"
	experiment = "11111111-1111-4111-8111-111111111111"
	rule       = "22222222-2222-4222-8222-222222222222"
)

func evaluated() map[string]any {
	return map[string]any{
		"version": "v1",
		"features": map[string]any{
			"new-checkout": map[string]any{"value": true, "reason": "rollout", "rule_id": rule},
			"button-label": map[string]any{"value": "Buy now", "reason": "experiment", "rule_id": rule, "experiment_id": experiment, "variant": "treatment"},
			"limit":        map[string]any{"value": 5.0, "reason": "default"},
			"ratio":        map[string]any{"value": 2.7, "reason": "default"},
			"theme":        map[string]any{"value": map[string]any{"dark": true}, "reason": "force", "rule_id": rule},
		},
	}
}

func evaluating(features func() map[string]any) *fakeAPI {
	return newFakeAPI(func(request seenRequest) answer {
		if strings.HasSuffix(request.URL, "/evaluate") {
			return answer{Status: http.StatusOK, Body: features()}
		}
		return answer{Status: http.StatusAccepted, Body: map[string]any{"accepted": 1}}
	})
}

func TestAClientKeyReadsItsValuesTypedWithFallbacks(t *testing.T) {
	ctx := context.Background()
	api := evaluating(evaluated)
	client, _ := New(clientKey, Options{HTTPClient: api.http(), Attributes: Attributes{"app_version": "2.0.0", "platform": "android"}, FlushInterval: -1})
	defer client.Close(ctx)
	flags, err := NewExperiments(client, ExperimentsOptions{RefreshInterval: -1})
	if err != nil {
		t.Fatal(err)
	}
	defer flags.Close()
	flags.Ready(ctx)

	want := map[string]any{"app_version": "2.0.0", "platform": "android", "device_id": client.DeviceID()}
	if got := api.requests()[0].Body["context"]; !reflect.DeepEqual(got, want) {
		t.Errorf("context %v, want %v", got, want)
	}
	if !flags.GetBool("new-checkout", false) {
		t.Error("GetBool")
	}
	if flags.GetString("new-checkout", "x") != "x" {
		t.Error("a value of another type gives the fallback")
	}
	if flags.GetFloat("limit", 1) != 5 || flags.GetInt("limit", 1) != 5 || flags.GetInt("ratio", 0) != 2 {
		t.Error("GetFloat, GetInt")
	}
	if got := flags.GetJSON("theme", nil); !reflect.DeepEqual(got, map[string]any{"dark": true}) {
		t.Errorf("GetJSON %v", got)
	}
	if flags.GetString("missing", "fallback") != "fallback" || flags.GetJSON("missing", 3) != 3 {
		t.Error("a missing value gives the fallback")
	}
	if flags.Version() != "v1" {
		t.Errorf("version %q", flags.Version())
	}
	if evaluation, ok := flags.Evaluation("limit"); !ok || evaluation.Reason != ReasonDefault {
		t.Errorf("evaluation %+v", evaluation)
	}
}

func TestAnExperimentValueReportsItsExposureOnceWithOnlyTheFieldsTheAPITakes(t *testing.T) {
	ctx := context.Background()
	api := evaluating(evaluated)
	client, _ := New(clientKey, Options{HTTPClient: api.http(), Attributes: Attributes{"platform": "ios", "app_version": "3.1", "plan": "pro", "country": "gr"}, FlushInterval: -1})
	defer client.Close(ctx)
	flags, _ := NewExperiments(client, ExperimentsOptions{RefreshInterval: -1})
	defer flags.Close()
	flags.Ready(ctx)
	flags.GetString("button-label", "Buy")
	flags.GetString("button-label", "Buy")
	flags.GetBool("new-checkout", false)
	if err := flags.Track("purchase", WithAmount(12.5), WithProperties(map[string]any{"sku": "a1"})); err != nil {
		t.Fatal(err)
	}
	if flags.Track("") == nil || flags.Track(strings.Repeat("x", 129)) == nil {
		t.Error("an event name is 1 to 128 characters")
	}
	client.Flush(ctx)

	events := api.events()
	if len(events) != 2 {
		t.Fatalf("%d events, want 2: %v", len(events), events)
	}
	exposure := events[0]
	if _, err := time.Parse(time.RFC3339, exposure["timestamp"].(string)); err != nil {
		t.Errorf("timestamp %v", exposure["timestamp"])
	}
	delete(exposure, "timestamp")
	want := map[string]any{"type": "exposure", "feature": "button-label", "value": "Buy now", "rule_id": rule, "experiment_id": experiment, "variant": "treatment", "device_id": client.DeviceID(), "platform": "ios", "app_version": "3.1", "country": "GR"}
	if !reflect.DeepEqual(exposure, want) {
		t.Errorf("exposure %v, want %v", exposure, want)
	}
	track := events[1]
	if track["type"] != "track" || track["name"] != "purchase" || track["amount"] != 12.5 || !reflect.DeepEqual(track["properties"], map[string]any{"sku": "a1"}) {
		t.Errorf("track %v", track)
	}
	if _, ok := track["plan"]; ok {
		t.Error("custom attributes stay out of events")
	}
}

func TestValuesKeptFromLastTimeAreReadAtOnceEvenOffline(t *testing.T) {
	ctx := context.Background()
	storage := MemoryStorage()
	online := evaluating(evaluated)
	first, _ := New(clientKey, Options{Storage: storage, HTTPClient: online.http(), FlushInterval: -1})
	flags, _ := NewExperiments(first, ExperimentsOptions{RefreshInterval: -1})
	flags.Ready(ctx)
	flags.Close()
	first.Close(ctx)

	down := accepting()
	down.offline = true
	offline, _ := New(clientKey, Options{Storage: storage, HTTPClient: down.http(), FlushInterval: -1, Logger: quiet()})
	defer offline.Close(ctx)
	again, _ := NewExperiments(offline, ExperimentsOptions{RefreshInterval: -1})
	defer again.Close()
	if !again.GetBool("new-checkout", false) {
		t.Error("the kept values weren't served")
	}
	again.Ready(ctx)
	if !again.GetBool("new-checkout", false) {
		t.Error("a failed read dropped the values held")
	}
}

func TestAChangeInTheValuesIsToldToListenersWithTheKeysThatChanged(t *testing.T) {
	ctx := context.Background()
	var mu sync.Mutex
	label := "Buy now"
	api := evaluating(func() map[string]any {
		mu.Lock()
		defer mu.Unlock()
		body := evaluated()
		body["version"] = label
		body["features"].(map[string]any)["button-label"] = map[string]any{"value": label, "reason": "force", "rule_id": rule}
		return body
	})
	client, _ := New(clientKey, Options{HTTPClient: api.http(), FlushInterval: -1})
	defer client.Close(ctx)
	flags, _ := NewExperiments(client, ExperimentsOptions{RefreshInterval: -1})
	defer flags.Close()
	flags.Ready(ctx)

	var told [][]string
	flags.OnChange(func(changed []string) {
		mu.Lock()
		defer mu.Unlock()
		told = append(told, changed)
	})
	mu.Lock()
	label = "Order"
	mu.Unlock()
	flags.Refresh(ctx)
	mu.Lock()
	if !reflect.DeepEqual(told, [][]string{{"button-label"}}) {
		t.Errorf("told %v", told)
	}
	mu.Unlock()
	if flags.GetString("button-label", "") != "Order" || flags.Revision() != 2 {
		t.Errorf("value %q, revision %d", flags.GetString("button-label", ""), flags.Revision())
	}

	client.SetAttributes(Attributes{"plan": "pro"})
	deadline := time.Now().Add(2 * time.Second)
	for api.last().Body["context"].(map[string]any)["plan"] != "pro" && time.Now().Before(deadline) {
		time.Sleep(5 * time.Millisecond)
	}
	if api.last().Body["context"].(map[string]any)["plan"] != "pro" {
		t.Error("a new attribute didn't read the values again")
	}
}

func TestIdentifySetsTheUserAndTellsTheAPI(t *testing.T) {
	ctx := context.Background()
	api := evaluating(evaluated)
	client, _ := New(clientKey, Options{HTTPClient: api.http(), FlushInterval: -1})
	defer client.Close(ctx)
	flags, _ := NewExperiments(client, ExperimentsOptions{RefreshInterval: -1})
	defer flags.Close()
	flags.Ready(ctx)
	flags.Identify("u-42")
	client.Flush(ctx)
	events := api.events()
	if client.UserID() != "u-42" || len(events) != 1 || events[0]["type"] != "identify" || events[0]["user_id"] != "u-42" {
		t.Errorf("user %q, events %v", client.UserID(), events)
	}
}

func TestEachClassTakesItsOwnKindOfKey(t *testing.T) {
	server, _ := New(serverKey, Options{FlushInterval: -1})
	if _, err := NewExperiments(server, ExperimentsOptions{}); err == nil {
		t.Error("Experiments took a server key")
	}
	client, _ := New(clientKey, Options{FlushInterval: -1})
	if _, err := NewLocalExperiments(client, LocalExperimentsOptions{}); err == nil {
		t.Error("LocalExperiments took a client key")
	}
}

func testRuleset(format int) map[string]any {
	return map[string]any{
		"format":      format,
		"app_id":      "app",
		"environment": map[string]any{"id": "env", "name": "Production", "kind": "production"},
		"attributes":  map[string]any{"platform": "string", "app_version": "version"},
		"features": map[string]any{
			"new-checkout": map[string]any{
				"type": "boolean", "default": false, "enabled": true, "prerequisites": []any{},
				"rules": []any{map[string]any{"id": rule, "type": "force", "conditions": map[string]any{"attribute": "app_version", "operator": "gte", "value": "2.0"}, "value": true}},
			},
			"layout": map[string]any{
				"type": "string", "default": "list", "enabled": true, "prerequisites": []any{},
				"rules": []any{map[string]any{"id": rule, "type": "experiment", "conditions": nil, "experiment": map[string]any{
					"id": experiment, "salt": "s", "traffic": 10000, "variants": []any{map[string]any{"key": "grid", "value": "grid", "weight": 10000}},
				}}},
			},
		},
		"segments":  map[string]any{},
		"overrides": map[string]any{},
		"holdout":   nil,
	}
}

func TestAServerKeyDownloadsOnceEvaluatesHereAndCountsEachDeviceOnce(t *testing.T) {
	ctx := context.Background()
	api := newFakeAPI(func(request seenRequest) answer {
		if strings.HasSuffix(request.URL, "/config") {
			if request.Header.Get("If-None-Match") == `"r1"` {
				return answer{Status: http.StatusNotModified, Header: map[string]string{"ETag": `"r1"`}}
			}
			return answer{Status: http.StatusOK, Body: map[string]any{"version": "r1", "ruleset": testRuleset(2)}, Header: map[string]string{"ETag": `"r1"`}}
		}
		return answer{Status: http.StatusAccepted, Body: map[string]any{}}
	})
	client, _ := New(serverKey, Options{HTTPClient: api.http(), FlushInterval: -1})
	defer client.Close(ctx)
	local, _ := NewLocalExperiments(client, LocalExperimentsOptions{RefreshInterval: -1})
	defer local.Close()
	local.Ready(ctx)
	local.Refresh(ctx)
	if api.count("/config") != 2 || api.requests()[1].Header.Get("If-None-Match") != `"r1"` {
		t.Errorf("config read %d times", api.count("/config"))
	}
	if _, version := local.Current(); version != "r1" {
		t.Errorf("a 304 dropped the ruleset held: %q", version)
	}

	if !local.GetBool(Attributes{"device_id": "d1", "app_version": "2.1.0"}, "new-checkout", false) {
		t.Error("d1 on 2.1.0")
	}
	if local.GetBool(Attributes{"device_id": "d1", "app_version": "1.9"}, "new-checkout", false) {
		t.Error("d1 on 1.9")
	}
	if local.GetBool(Attributes{"device_id": "d2"}, "new-checkout", false) {
		t.Error("d2 without a version")
	}
	if local.GetString(Attributes{"device_id": "d2", "user_id": "u9"}, "layout", "list") != "grid" {
		t.Error("the experiment's variant")
	}
	local.GetString(Attributes{"device_id": "d2", "user_id": "u9"}, "layout", "list")
	if local.Evaluate(Attributes{"device_id": "d1"}, "missing").Reason != ReasonUnknown {
		t.Error("an unknown feature")
	}
	if err := local.Track(Attributes{"device_id": "d1"}, "purchase", WithAmount(3)); err != nil {
		t.Fatal(err)
	}
	if local.Track(Attributes{}, "purchase") == nil {
		t.Error("an event without its device")
	}
	client.Flush(ctx)

	var seen []string
	for _, event := range api.events() {
		seen = append(seen, event["type"].(string)+":"+event["device_id"].(string))
	}
	want := []string{"identify:d1", "identify:d2", "exposure:d2", "track:d1"}
	if !reflect.DeepEqual(seen, want) {
		t.Errorf("events %v, want %v", seen, want)
	}
	if exposure := api.events()[2]; exposure["user_id"] != "u9" || exposure["variant"] != "grid" {
		t.Errorf("exposure %v", exposure)
	}
}

func TestARulesetOfAFormatThisSDKDoesNotKnowIsRefusedAndTheOneHeldStays(t *testing.T) {
	ctx := context.Background()
	var mu sync.Mutex
	reply := map[string]any{"version": "r0", "ruleset": testRuleset(1)}
	api := newFakeAPI(func(request seenRequest) answer {
		mu.Lock()
		defer mu.Unlock()
		if strings.HasSuffix(request.URL, "/config") {
			return answer{Status: http.StatusOK, Body: reply}
		}
		return answer{Status: http.StatusAccepted, Body: map[string]any{}}
	})
	set := func(next map[string]any) {
		mu.Lock()
		defer mu.Unlock()
		reply = next
	}
	client, _ := New(serverKey, Options{HTTPClient: api.http(), FlushInterval: -1, Logger: quiet()})
	defer client.Close(ctx)
	local, _ := NewLocalExperiments(client, LocalExperimentsOptions{RefreshInterval: -1})
	defer local.Close()
	local.Ready(ctx)
	device := Attributes{"device_id": "d1", "app_version": "2.1.0"}
	if ruleset, _ := local.Current(); ruleset != nil || local.GetBool(device, "new-checkout", false) {
		t.Error("nothing is held before a ruleset it reads")
	}

	set(map[string]any{"version": "r1", "ruleset": testRuleset(2)})
	local.Refresh(ctx)
	unknown := testRuleset(3)
	unknown["features"] = map[string]any{}
	set(map[string]any{"version": "r2", "ruleset": unknown})
	local.Refresh(ctx)
	if _, version := local.Current(); version != "r1" || !local.GetBool(device, "new-checkout", false) {
		t.Errorf("an unknown format replaced the ruleset held: %q", version)
	}
}
