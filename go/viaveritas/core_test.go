package viaveritas

import (
	"context"
	"errors"
	"math"
	"net/http"
	"path/filepath"
	"reflect"
	"regexp"
	"strings"
	"testing"
	"time"
)

const clientKey = "vvpk_live_abcdefghijklmnopqrstuvwxyz012345"

func accepting() *fakeAPI {
	return newFakeAPI(func(seenRequest) answer { return answer{Status: http.StatusAccepted, Body: map[string]any{}} })
}

func TestAKeySaysItsKindAndEnvironment(t *testing.T) {
	cases := map[string][2]string{
		"vvpk_live_abc": {"client", "production"},
		"vvsk_test_abc": {"server", "development"},
		" vvsk_live_x ": {"server", "production"},
	}
	for key, want := range cases {
		kind, environment, ok := ParseKey(key)
		if !ok || string(kind) != want[0] || string(environment) != want[1] {
			t.Errorf("ParseKey(%q) = %s, %s, %v", key, kind, environment, ok)
		}
	}
	for _, key := range []string{"vvsk_dev_abc", "vvsk_stg_abc", "sk_live_abc", "vvpk_prod_abc", "vvpk_live_", "nope"} {
		if _, _, ok := ParseKey(key); ok {
			t.Errorf("ParseKey(%q) should fail", key)
		}
	}
	if _, err := New("nope", Options{}); err == nil {
		t.Error("New takes only an app key")
	}
}

func TestTheDeviceIDIsMadeOnceAndKept(t *testing.T) {
	ctx := context.Background()
	storage := MemoryStorage()
	api := accepting()
	first, _ := New(clientKey, Options{Storage: storage, HTTPClient: api.http(), FlushInterval: -1})
	if !regexp.MustCompile(`^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$`).MatchString(first.DeviceID()) {
		t.Fatalf("not a UUID v4: %q", first.DeviceID())
	}
	second, _ := New(clientKey, Options{Storage: storage, HTTPClient: api.http(), FlushInterval: -1})
	if second.DeviceID() != first.DeviceID() {
		t.Errorf("a second start made another id: %q, %q", first.DeviceID(), second.DeviceID())
	}
	own, _ := New(clientKey, Options{Storage: storage, HTTPClient: api.http(), DeviceID: "mine", FlushInterval: -1})
	if own.DeviceID() != "mine" {
		t.Errorf("the app's own id: %q", own.DeviceID())
	}
	for _, it := range []*Client{first, second, own} {
		it.Close(ctx)
	}
}

func TestAFileKeepsTheDeviceIDAcrossRuns(t *testing.T) {
	path := filepath.Join(t.TempDir(), "state", "viaveritas.json")
	first, _ := New(clientKey, Options{Storage: FileStorage(path), FlushInterval: -1})
	second, _ := New(clientKey, Options{Storage: FileStorage(path), FlushInterval: -1})
	if first.DeviceID() == "" || second.DeviceID() != first.DeviceID() {
		t.Errorf("the file kept no id: %q, %q", first.DeviceID(), second.DeviceID())
	}
}

func TestRequestsCarryTheKeyAndTheSDK(t *testing.T) {
	api := newFakeAPI(func(seenRequest) answer {
		return answer{Status: http.StatusOK, Body: map[string]any{"ok": true}, Header: map[string]string{"ETag": `"v1"`}}
	})
	client, _ := New(clientKey, Options{HTTPClient: api.http(), BaseURL: "https://api.example.test/", Headers: map[string]string{"x-app-package": "com.shop"}, FlushInterval: -1})
	defer client.Close(context.Background())
	response, err := client.Request(context.Background(), http.MethodGet, "/experiments/v1/config", RequestOptions{ETag: "v0"})
	if err != nil {
		t.Fatal(err)
	}
	seen := api.requests()[0]
	if seen.URL != "https://api.example.test/experiments/v1/config" {
		t.Errorf("url %q", seen.URL)
	}
	if seen.Header.Get("Authorization") != "Bearer "+clientKey {
		t.Errorf("authorization %q", seen.Header.Get("Authorization"))
	}
	if seen.Header.Get("If-None-Match") != `"v0"` {
		t.Errorf("if-none-match %q", seen.Header.Get("If-None-Match"))
	}
	if seen.Header.Get("X-App-Package") != "com.shop" {
		t.Errorf("x-app-package %q", seen.Header.Get("X-App-Package"))
	}
	if !strings.HasPrefix(seen.Header.Get("X-Viaveritas-Sdk"), "go/") {
		t.Errorf("x-viaveritas-sdk %q", seen.Header.Get("X-Viaveritas-Sdk"))
	}
	if response.Status != 200 || string(response.Body) != `{"ok":true}` || response.ETag != `"v1"` {
		t.Errorf("response %+v", response)
	}
}

func TestARefusalFailsWithItsCodeAndTheNetworkIsRetryable(t *testing.T) {
	ctx := context.Background()
	refusing := newFakeAPI(func(seenRequest) answer {
		return answer{Status: 401, Body: map[string]any{"status_code": 401, "message": "unknown app key", "message_code": "app.key-invalid"}, Header: map[string]string{"Retry-After": "3"}}
	})
	refused, _ := New(clientKey, Options{HTTPClient: refusing.http(), FlushInterval: -1})
	_, err := refused.Request(ctx, http.MethodPost, "experiments/v1/evaluate", RequestOptions{Body: map[string]any{}})
	var failure *Error
	if !errors.As(err, &failure) || failure.Code != "app.key-invalid" || failure.Status != 401 || failure.Retryable() || failure.RetryAfter != 3*time.Second {
		t.Errorf("refusal %#v", err)
	}

	down := accepting()
	down.offline = true
	offline, _ := New(clientKey, Options{HTTPClient: down.http(), FlushInterval: -1})
	_, err = offline.Request(ctx, http.MethodGet, "x", RequestOptions{})
	if !errors.As(err, &failure) || failure.Status != 0 || !failure.Retryable() {
		t.Errorf("network %#v", err)
	}
}

func TestEventsAreBatchedKeptThroughAFailureAndSentLater(t *testing.T) {
	ctx := context.Background()
	storage := MemoryStorage()
	up := false
	api := newFakeAPI(func(seenRequest) answer {
		if up {
			return answer{Status: http.StatusAccepted, Body: map[string]any{"accepted": 1}}
		}
		return answer{Status: http.StatusServiceUnavailable, Body: map[string]any{"message": "down"}}
	})
	client, _ := New(clientKey, Options{Storage: storage, HTTPClient: api.http(), FlushInterval: -1, UserID: "u1", Logger: quiet()})
	client.Enqueue("experiments/v1/events", map[string]any{"type": "track", "name": "purchase"})
	client.Enqueue("experiments/v1/events", map[string]any{"type": "track", "name": "signup"})
	client.Flush(ctx)

	sent := api.requests()
	if len(sent) != 1 {
		t.Fatalf("%d requests, want 1", len(sent))
	}
	events := sent[0].Body["events"].([]any)
	first := events[0].(map[string]any)
	if len(events) != 2 || first["device_id"] != client.DeviceID() || first["user_id"] != "u1" {
		t.Errorf("batch %v", events)
	}
	if _, err := time.Parse(time.RFC3339, first["timestamp"].(string)); err != nil {
		t.Errorf("timestamp %v", first["timestamp"])
	}
	client.Close(ctx)
	if len(api.requests()) != 1 {
		t.Errorf("closing sent again while the failed batch waits")
	}

	// A new start sends what the last left.
	up = true
	next, _ := New(clientKey, Options{Storage: storage, HTTPClient: api.http(), FlushInterval: -1})
	next.Flush(ctx)
	last := api.last().Body["events"].([]any)
	if len(last) != 2 || last[1].(map[string]any)["name"] != "signup" {
		t.Errorf("the next start sent %v", last)
	}
	next.Close(ctx)
}

func TestABatchTheAPIRefusesIsDropped(t *testing.T) {
	ctx := context.Background()
	api := newFakeAPI(func(seenRequest) answer {
		return answer{Status: 400, Body: map[string]any{"message": "bad", "message_code": "validation"}}
	})
	client, _ := New(clientKey, Options{HTTPClient: api.http(), FlushInterval: -1, Logger: quiet()})
	client.Enqueue("r", map[string]any{"type": "track", "name": "x"})
	client.Flush(ctx)
	client.Flush(ctx)
	if len(api.requests()) != 1 {
		t.Errorf("%d requests, want 1", len(api.requests()))
	}
	client.Close(ctx)
}

func TestFlushAtSendsAtOnce(t *testing.T) {
	api := accepting()
	client, _ := New(clientKey, Options{HTTPClient: api.http(), FlushInterval: -1, FlushAt: 2})
	defer client.Close(context.Background())
	client.Enqueue("experiments/v1/events", map[string]any{"type": "track", "name": "a"})
	client.Enqueue("experiments/v1/events", map[string]any{"type": "track", "name": "b"})
	deadline := time.Now().Add(2 * time.Second)
	for api.count("/events") == 0 && time.Now().Before(deadline) {
		time.Sleep(5 * time.Millisecond)
	}
	if api.count("/events") != 1 {
		t.Errorf("two events waiting weren't sent")
	}
}

func TestAttributesChangeByPatchNilRemovingOne(t *testing.T) {
	client, _ := New(clientKey, Options{Attributes: Attributes{"app_version": "1.2.0", "plan": "pro"}, FlushInterval: -1})
	defer client.Close(context.Background())
	told := 0
	client.OnContextChange(func() { told++ })
	client.SetAttributes(Attributes{"plan": nil, "country": "GR"})
	want := Attributes{"app_version": "1.2.0", "country": "GR", "device_id": client.DeviceID()}
	if got := client.Context(); !reflect.DeepEqual(got, want) {
		t.Errorf("context %v, want %v", got, want)
	}
	client.SetUserID("u2")
	if client.Context()["user_id"] != "u2" {
		t.Errorf("user %v", client.Context()["user_id"])
	}
	if told != 2 {
		t.Errorf("told %d times, want 2", told)
	}
}

func TestStorageIsNamespacedByTheKey(t *testing.T) {
	client, _ := New(clientKey, Options{FlushInterval: -1})
	if got := client.StorageKey("events"); got != "vv:vvpk_live_abcd:events" {
		t.Errorf("storage key %q", got)
	}
}

func TestNumbersReadAsJavaScriptReadsThem(t *testing.T) {
	texts := map[float64]string{
		5: "5", -5: "-5", 0.1: "0.1", 1.5: "1.5", 1e21: "1e+21", 1e-7: "1e-7", 1.5e-6: "0.0000015", 123e-20: "1.23e-18",
		123456789012345680000: "123456789012345680000", 2.5e25: "2.5e+25", math.Copysign(0, -1): "0", 0.000001: "0.000001",
		math.Inf(1): "Infinity", math.Inf(-1): "-Infinity", 100: "100", 1234.5678: "1234.5678",
	}
	for number, want := range texts {
		if got := JSString(number); got != want {
			t.Errorf("JSString(%v) = %q, want %q", number, got, want)
		}
	}
	if JSString(math.NaN()) != "NaN" {
		t.Error("JSString(NaN)")
	}

	numbers := map[string]float64{
		" 17 ": 17, "0x10": 16, "0X1f": 31, "0b101": 5, "0o17": 15, "": 0, "  ": 0, "1e3": 1000, "-2.5": -2.5, ".5": 0.5,
		"5.": 5, "+3": 3, "Infinity": math.Inf(1), "-Infinity": math.Inf(-1), "1e400": math.Inf(1),
	}
	for text, want := range numbers {
		if got := JSNumber(text); got != want {
			t.Errorf("JSNumber(%q) = %v, want %v", text, got, want)
		}
	}
	for _, text := range []string{"abc", "1_000", "0x", "-0x10", "1,5", "12px", "infinity", "NaN"} {
		if got := JSNumber(text); !math.IsNaN(got) {
			t.Errorf("JSNumber(%q) = %v, want NaN", text, got)
		}
	}

	if got := CanonicalJSON(map[string]any{"b": []any{1, "<x>", nil}, "a": true, "c": 2.0}); got != `{"a":true,"b":[1,"<x>",null],"c":2}` {
		t.Errorf("CanonicalJSON = %s", got)
	}
}
