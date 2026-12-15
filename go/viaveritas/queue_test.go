package viaveritas

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"net/http"
	"reflect"
	"strings"
	"sync"
	"testing"
	"time"
)

func eventually(t *testing.T, ok func() bool) {
	t.Helper()
	deadline := time.Now().Add(3 * time.Second)
	for !ok() {
		if time.Now().After(deadline) {
			t.Fatal("timed out")
		}
		time.Sleep(5 * time.Millisecond)
	}
}

func names(events []map[string]any) []string {
	out := make([]string, 0, len(events))
	for _, it := range events {
		name, _ := it["name"].(string)
		out = append(out, name)
	}
	return out
}

func numbered(prefix string, count int) []string {
	out := make([]string, count)
	for i := range out {
		out[i] = fmt.Sprintf("%s%d", prefix, i)
	}
	return out
}

// queued are the events a client holds now, in order.
func queued(client *Client, route string) []map[string]any {
	client.queue.mu.Lock()
	defer client.queue.mu.Unlock()
	var out []map[string]any
	if r := client.queue.routes[route]; r != nil {
		for _, raw := range r.events {
			var event map[string]any
			_ = json.Unmarshal(raw, &event)
			out = append(out, event)
		}
	}
	return out
}

func TestAnEventTheAPIWouldRefuseIsNeverQueued(t *testing.T) {
	ctx := context.Background()
	api := accepting()
	client, _ := New(clientKey, Options{HTTPClient: api.http(), FlushInterval: -1, Logger: quiet()})
	defer client.Close(ctx)
	route := "experiments/v1/events"
	client.Enqueue(route, map[string]any{"type": "track", "name": "long-device", "device_id": strings.Repeat("d", 256)})
	client.Enqueue(route, map[string]any{"type": "track", "name": "blank-device", "device_id": "   "})
	client.Enqueue(route, map[string]any{"type": "track", "name": "number-device", "device_id": 5})
	client.Enqueue(route, map[string]any{"type": "track", "name": "nan", "amount": math.NaN()})
	client.Enqueue(route, map[string]any{"type": "track", "name": "channel", "value": make(chan int)})
	client.Enqueue(route, map[string]any{"type": "track", "name": "huge", "value": strings.Repeat("x", 32*1024)})
	client.Enqueue(route, map[string]any{"type": "track", "name": "padded", "device_id": " " + strings.Repeat("d", 255) + " "})
	client.Enqueue(route, map[string]any{"type": "track", "name": "long-user", "user_id": strings.Repeat("u", 256)})
	client.Enqueue(route, map[string]any{"type": "track", "name": "number-user", "user_id": 7})
	client.Enqueue(route, map[string]any{"type": "track", "name": "user", "user_id": strings.Repeat("u", 255)})
	client.Flush(ctx)

	events := api.events()
	if got := names(events); !reflect.DeepEqual(got, []string{"padded", "long-user", "number-user", "user"}) {
		t.Fatalf("sent %v", got)
	}
	for _, it := range events[1:3] {
		if _, ok := it["user_id"]; ok {
			t.Errorf("%v kept its user_id", it["name"])
		}
	}
	if events[3]["user_id"] != strings.Repeat("u", 255) {
		t.Error("a user_id of 255 characters was left out")
	}
}

func TestAnEventCarriesOnlyWhatTheAPITakesOfTheDevice(t *testing.T) {
	got := eventDevice(Attributes{"platform": strings.Repeat("p", 33), "app_version": "1.0", "language": strings.Repeat("é", 17), "os_version": "", "country": "12"})
	if !reflect.DeepEqual(got, map[string]any{"app_version": "1.0"}) {
		t.Errorf("eventDevice %v", got)
	}
	if got := eventDevice(Attributes{"country": "gr", "language": strings.Repeat("😀", 8)}); !reflect.DeepEqual(got, map[string]any{"country": "GR", "language": strings.Repeat("😀", 8)}) {
		t.Errorf("eventDevice %v", got)
	}
	for _, country := range []string{"é", "g", "gre", "g1"} {
		if _, ok := eventDevice(Attributes{"country": country})["country"]; ok {
			t.Errorf("country %q", country)
		}
	}
}

func TestPropertiesKeepOnlyWhatTheAPITakes(t *testing.T) {
	properties := map[string]any{
		"":                      "empty name",
		strings.Repeat("n", 65): 1,
		"nan":                   math.NaN(),
		"inf":                   math.Inf(1),
		"list":                  []any{1},
		"map":                   map[string]any{"a": 1},
		"long":                  strings.Repeat("x", 1025),
		"number":                json.Number("1e999"),
		"text":                  strings.Repeat("x", 1024),
		"count":                 3,
		"yes":                   true,
		"none":                  nil,
	}
	event, err := trackEvent("purchase", []TrackOption{WithProperties(properties), WithAmount(math.Inf(-1))})
	if err != nil {
		t.Fatal(err)
	}
	want := map[string]any{"text": strings.Repeat("x", 1024), "count": 3.0, "yes": true, "none": nil}
	if !reflect.DeepEqual(event["properties"], want) {
		t.Errorf("properties %v", event["properties"])
	}
	if _, ok := event["amount"]; ok {
		t.Error("an amount that isn't finite")
	}

	many := map[string]any{"nan": math.NaN()}
	for _, name := range numbered("p", 60) {
		many[name] = name
	}
	event, _ = trackEvent("x", []TrackOption{WithProperties(many)})
	kept := event["properties"].(map[string]any)
	if _, ok := kept["nan"]; len(kept) != 50 || ok {
		t.Errorf("%d properties", len(kept))
	}
	event, _ = trackEvent("x", []TrackOption{WithProperties(map[string]any{"nan": math.NaN()})})
	if _, ok := event["properties"]; ok {
		t.Error("no property left still sent properties")
	}
	if _, err := trackEvent(strings.Repeat("😀", 64)+"x", nil); err == nil {
		t.Error("a name of 129 code units")
	}
}

func TestAFullRouteDropsTheNewEventNeverOneWaiting(t *testing.T) {
	ctx := context.Background()
	api := accepting()
	api.offline = true
	client, _ := New(clientKey, Options{HTTPClient: api.http(), FlushInterval: -1, FlushAt: 1 << 30, Logger: quiet()})
	defer client.Close(ctx)
	for _, name := range numbered("e", 1005) {
		client.Enqueue(eventsRoute, map[string]any{"type": "track", "name": name})
	}
	if got := names(queued(client, eventsRoute)); !reflect.DeepEqual(got, numbered("e", 1000)) {
		t.Errorf("%d held, the last %v", len(got), got[len(got)-1])
	}

	big := strings.Repeat("x", 30_000)
	for _, name := range numbered("b", 40) {
		client.Enqueue("bytes", map[string]any{"type": "track", "name": name, "value": big})
	}
	held := queued(client, "bytes")
	if len(held) != 33 || held[32]["name"] != "b32" {
		t.Errorf("%d events of 30 KB held", len(held))
	}
}

func TestABatchHoldsAtMost500EventsAMegabyteAndItsLimit(t *testing.T) {
	text := func(size int) json.RawMessage { return json.RawMessage(`"` + strings.Repeat("x", size-2) + `"`) }
	r := &route{limit: maxBatch, events: []json.RawMessage{text(400_000), text(400_000), text(400_000)}}
	if body, count := r.next(); count != 2 || len(body) > maxBatchBytes || !json.Valid(body) {
		t.Errorf("%d events in %d bytes", count, len(body))
	}
	r = &route{limit: maxBatch, events: []json.RawMessage{text(maxEventBytes)}}
	if _, count := r.next(); count != 1 {
		t.Errorf("%d events", count)
	}
	r = &route{limit: maxBatch}
	for i := 0; i < 700; i++ {
		r.events = append(r.events, json.RawMessage(`{}`))
	}
	if body, count := r.next(); count != maxBatch || string(body[:14]) != `{"events":[{},` {
		t.Errorf("%d events", count)
	}
	r.limit = 3
	if body, count := r.next(); count != 3 || string(body) != `{"events":[{},{},{}]}` {
		t.Errorf("%d events: %s", count, body)
	}
}

// refusing answers status to any batch holding an event named bad, and takes the rest.
func refusing(status int) *fakeAPI {
	return newFakeAPI(func(request seenRequest) answer {
		for _, it := range request.Body["events"].([]any) {
			if it.(map[string]any)["name"] == "bad" {
				return answer{Status: status, Body: map[string]any{"message": "no"}}
			}
		}
		return answer{Status: http.StatusAccepted, Body: map[string]any{}}
	})
}

// accepted are the names of the events refusing took, in order.
func accepted(api *fakeAPI) []string {
	var out []string
	for _, request := range api.requests() {
		batch := names(toEvents(request.Body["events"]))
		if !strings.Contains(" "+strings.Join(batch, " ")+" ", " bad ") {
			out = append(out, batch...)
		}
	}
	return out
}

func toEvents(value any) []map[string]any {
	var out []map[string]any
	for _, it := range value.([]any) {
		out = append(out, it.(map[string]any))
	}
	return out
}

func TestAMalformedBatchIsSplitUntilTheEventAtFaultIsDroppedAlone(t *testing.T) {
	for _, status := range []int{http.StatusBadRequest, http.StatusRequestEntityTooLarge} {
		ctx := context.Background()
		api := refusing(status)
		client, _ := New(clientKey, Options{HTTPClient: api.http(), FlushInterval: -1, FlushAt: 1 << 30, Logger: quiet()})
		sent := numbered("e", 20)
		for i, name := range sent {
			if i == 13 {
				client.Enqueue(eventsRoute, map[string]any{"type": "track", "name": "bad"})
			}
			client.Enqueue(eventsRoute, map[string]any{"type": "track", "name": name})
		}
		client.Flush(ctx)
		if got := accepted(api); !reflect.DeepEqual(got, sent) {
			t.Errorf("%d: sent %v", status, got)
		}
		if left := queued(client, eventsRoute); len(left) != 0 {
			t.Errorf("%d: %d left", status, len(left))
		}
		if limit := client.queue.routes[eventsRoute].limit; limit != maxBatch {
			t.Errorf("%d: limit %d after", status, limit)
		}
		client.Close(ctx)
	}
}

func TestABatchTheServerFailsThreeTimesIsSplitOnceOthersGetThrough(t *testing.T) {
	ctx := context.Background()
	api := refusing(http.StatusServiceUnavailable)
	client, _ := New(clientKey, Options{HTTPClient: api.http(), FlushInterval: -1, FlushAt: 1 << 30, Logger: quiet()})
	defer client.Close(ctx)
	sent := numbered("e", 10)
	for i, name := range sent {
		if i == 3 {
			client.Enqueue(eventsRoute, map[string]any{"type": "track", "name": "bad"})
		}
		client.Enqueue(eventsRoute, map[string]any{"type": "track", "name": name})
	}
	for i := 0; i < 60 && len(queued(client, eventsRoute)) > 0; i++ {
		client.queue.flush(ctx, true)
	}
	if got := accepted(api); !reflect.DeepEqual(got, sent) {
		t.Errorf("sent %v", got)
	}
}

func TestAnEventTheServerFailsIsKeptWhileNothingGetsThrough(t *testing.T) {
	ctx := context.Background()
	api := refusing(http.StatusInternalServerError)
	client, _ := New(clientKey, Options{HTTPClient: api.http(), FlushInterval: -1, FlushAt: 1 << 30, Logger: quiet()})
	defer client.Close(ctx)
	client.Enqueue(eventsRoute, map[string]any{"type": "track", "name": "bad"})
	client.Enqueue(eventsRoute, map[string]any{"type": "track", "name": "e1"})
	client.Enqueue(eventsRoute, map[string]any{"type": "track", "name": "e2"})
	for i := 0; i < 40; i++ {
		client.queue.flush(ctx, true)
	}
	if got := names(queued(client, eventsRoute)); !reflect.DeepEqual(got, []string{"bad", "e1", "e2"}) {
		t.Errorf("held %v", got)
	}
	if got := accepted(api); len(got) != 0 {
		t.Errorf("accepted %v", got)
	}
}

func TestALoneEventIsKeptThroughAnOutageAfterASuccess(t *testing.T) {
	ctx := context.Background()
	var mu sync.Mutex
	down := false
	api := newFakeAPI(func(seenRequest) answer {
		mu.Lock()
		defer mu.Unlock()
		if down {
			return answer{Status: http.StatusServiceUnavailable, Body: map[string]any{}}
		}
		return answer{Status: http.StatusAccepted, Body: map[string]any{}}
	})
	client, _ := New(clientKey, Options{HTTPClient: api.http(), FlushInterval: -1, FlushAt: 1 << 30, Logger: quiet()})
	defer client.Close(ctx)
	client.Enqueue(eventsRoute, map[string]any{"type": "track", "name": "first"})
	client.Flush(ctx)
	mu.Lock()
	down = true
	mu.Unlock()
	client.Enqueue(eventsRoute, map[string]any{"type": "track", "name": "lone"})
	for i := 0; i < 10; i++ {
		client.queue.flush(ctx, true)
	}
	if got := names(queued(client, eventsRoute)); !reflect.DeepEqual(got, []string{"lone"}) {
		t.Errorf("held %v", got)
	}
	client.queue.mu.Lock()
	limit := client.queue.routes[eventsRoute].limit
	client.queue.mu.Unlock()
	if limit != maxBatch {
		t.Errorf("limit %d", limit)
	}
}

func TestNoEventWaitingIsLostWhenTheRouteFillsDuringASend(t *testing.T) {
	ctx := context.Background()
	release := make(chan struct{})
	arrived := make(chan struct{}, 1)
	var once sync.Once
	api := newFakeAPI(func(seenRequest) answer {
		once.Do(func() {
			arrived <- struct{}{}
			<-release
		})
		return answer{Status: http.StatusAccepted, Body: map[string]any{}}
	})
	client, _ := New(clientKey, Options{HTTPClient: api.http(), FlushInterval: -1, FlushAt: 1 << 30, Logger: quiet()})
	defer client.Close(ctx)
	all := numbered("e", 1300)
	for _, name := range all[:10] {
		client.Enqueue(eventsRoute, map[string]any{"type": "track", "name": name})
	}
	done := make(chan struct{})
	go func() {
		client.Flush(ctx)
		close(done)
	}()
	<-arrived
	for _, name := range all[10:] {
		client.Enqueue(eventsRoute, map[string]any{"type": "track", "name": name})
	}
	close(release)
	<-done
	client.Flush(ctx)
	if got := names(api.events()); !reflect.DeepEqual(got, all[:1000]) {
		t.Errorf("sent %d events, the last %v", len(got), got[len(got)-1])
	}
}

func TestRetryAfterIsAFiniteWaitOfAnHourAtMost(t *testing.T) {
	cases := map[string]time.Duration{
		"3": 3 * time.Second, " 1.5 ": 1500 * time.Millisecond, "99999": time.Hour, "1e300": time.Hour,
		"Inf": 0, "NaN": 0, "-1": 0, "0": 0, "soon": 0, "": 0,
	}
	for header, want := range cases {
		if got := retryAfter(header); got != want {
			t.Errorf("retryAfter(%q) = %v, want %v", header, got, want)
		}
	}
	for failures, want := range map[int]time.Duration{0: time.Second, 1: time.Second, 2: 2 * time.Second, 6: 32 * time.Second, 7: time.Minute, 35: time.Minute, 56: time.Minute, 1 << 20: time.Minute} {
		if got := backoff(failures); got != want {
			t.Errorf("backoff(%d) = %v, want %v", failures, got, want)
		}
	}

	ctx := context.Background()
	api := newFakeAPI(func(seenRequest) answer {
		return answer{Status: http.StatusTooManyRequests, Body: map[string]any{}, Header: map[string]string{"Retry-After": "86400"}}
	})
	client, _ := New(clientKey, Options{HTTPClient: api.http(), FlushInterval: -1, Logger: quiet()})
	defer client.Close(ctx)
	client.Enqueue(eventsRoute, map[string]any{"type": "track", "name": "x"})
	client.Flush(ctx)
	client.queue.mu.Lock()
	wait := time.Until(client.queue.notBefore)
	client.queue.mu.Unlock()
	if wait > time.Hour || wait < 59*time.Minute {
		t.Errorf("waits %v", wait)
	}
}

func TestABodyThatIsNotJSONIsALocalFailureNotTheNetwork(t *testing.T) {
	client, _ := New(clientKey, Options{HTTPClient: accepting().http(), FlushInterval: -1})
	defer client.Close(context.Background())
	_, err := client.Request(context.Background(), http.MethodPost, "x", RequestOptions{Body: map[string]any{"n": math.NaN()}})
	var failure *Error
	if !errors.As(err, &failure) || failure.Status != 0 || !failure.local || failure.Retryable() {
		t.Errorf("%#v", err)
	}
}

type panicking struct{}

func (panicking) RoundTrip(*http.Request) (*http.Response, error) { panic("boom") }

func TestNothingASendDoesEscapesTheQueue(t *testing.T) {
	ctx := context.Background()
	client, _ := New(clientKey, Options{HTTPClient: &http.Client{Transport: panicking{}}, FlushInterval: -1, Logger: quiet()})
	defer client.Close(ctx)
	client.Enqueue(eventsRoute, map[string]any{"type": "track", "name": "a"})
	client.Enqueue(eventsRoute, map[string]any{"type": "track", "name": "b"})
	client.Flush(ctx)
	if left := queued(client, eventsRoute); len(left) != 0 {
		t.Errorf("%d left", len(left))
	}
}

func TestEventsKeptAreTakenBackWithinTheLimits(t *testing.T) {
	ctx := context.Background()
	storage := MemoryStorage()
	now := time.Now().UTC()
	stamp := func(at time.Time) string { return at.Format("2006-01-02T15:04:05.000Z") }
	var kept []any
	kept = append(kept,
		map[string]any{"type": "track", "name": "old", "device_id": "d", "timestamp": stamp(now.Add(-8 * 24 * time.Hour))},
		map[string]any{"type": "track", "name": "long", "device_id": strings.Repeat("d", 256)},
		map[string]any{"type": "track", "name": "none"},
		"not an event",
	)
	for _, name := range numbered("e", 1010) {
		kept = append(kept, map[string]any{"type": "track", "name": name, "device_id": "d", "timestamp": stamp(now)})
	}
	data, _ := json.Marshal(map[string]any{"experiments/v1/events": kept})
	_ = storage.Set("vv:"+clientKey[:14]+":events", string(data))

	again, _ := New(clientKey, Options{Storage: storage, HTTPClient: accepting().http(), FlushInterval: -1, FlushAt: 1 << 30, Logger: quiet()})
	defer again.Close(ctx)
	if got := names(queued(again, "experiments/v1/events")); !reflect.DeepEqual(got, numbered("e", 1000)) {
		t.Errorf("took back %d, the first %v", len(got), got[:1])
	}
}

type countingStorage struct {
	Storage
	mu   sync.Mutex
	sets int
}

func (s *countingStorage) Set(key, value string) error {
	s.mu.Lock()
	s.sets++
	s.mu.Unlock()
	return s.Storage.Set(key, value)
}

func TestTheQueueIsKeptOnceForABurst(t *testing.T) {
	storage := &countingStorage{Storage: MemoryStorage()}
	api := accepting()
	api.offline = true
	client, _ := New(clientKey, Options{Storage: storage, HTTPClient: api.http(), FlushInterval: -1, FlushAt: 1 << 30, Logger: quiet()})
	defer client.Close(context.Background())
	storage.mu.Lock()
	before := storage.sets
	storage.mu.Unlock()
	for _, name := range numbered("e", 200) {
		client.Enqueue(eventsRoute, map[string]any{"type": "track", "name": name})
	}
	eventually(t, func() bool {
		storage.mu.Lock()
		defer storage.mu.Unlock()
		return storage.sets > before
	})
	time.Sleep(2 * saveAfter)
	storage.mu.Lock()
	defer storage.mu.Unlock()
	if writes := storage.sets - before; writes > 2 {
		t.Errorf("%d writes for 200 events", writes)
	}
}

func TestAnAnswerOver10MBFailsAsTheNetwork(t *testing.T) {
	api := newFakeAPI(func(seenRequest) answer {
		return answer{Status: http.StatusOK, Body: strings.Repeat("x", maxResponseBytes)}
	})
	client, _ := New(clientKey, Options{HTTPClient: api.http(), FlushInterval: -1})
	defer client.Close(context.Background())
	_, err := client.Request(context.Background(), http.MethodGet, "experiments/v1/config", RequestOptions{})
	var failure *Error
	if !errors.As(err, &failure) || failure.Status != 0 {
		t.Errorf("%#v", err)
	}
}

type stalling struct{}

func (stalling) RoundTrip(request *http.Request) (*http.Response, error) {
	reader, writer := io.Pipe()
	go func() {
		<-request.Context().Done()
		writer.CloseWithError(request.Context().Err())
	}()
	return &http.Response{StatusCode: http.StatusOK, Header: http.Header{}, Body: reader, Request: request}, nil
}

func TestTheTimeoutCoversTheAnswersBody(t *testing.T) {
	client, _ := New(clientKey, Options{HTTPClient: &http.Client{Transport: stalling{}}, Timeout: 50 * time.Millisecond, FlushInterval: -1})
	defer client.Close(context.Background())
	started := time.Now()
	_, err := client.Request(context.Background(), http.MethodGet, "experiments/v1/config", RequestOptions{})
	var failure *Error
	if !errors.As(err, &failure) || failure.Status != 0 || time.Since(started) > 2*time.Second {
		t.Errorf("%#v after %v", err, time.Since(started))
	}
}
