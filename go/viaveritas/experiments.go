package viaveritas

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"sort"
	"sync"
	"time"
)

// ExperimentsOptions are how [Experiments] reads its values. Every field may be left out.
type ExperimentsOptions struct {
	// RefreshInterval is how often the values are read again; 5 minutes when 0, never by time when negative.
	RefreshInterval time.Duration
	// ForegroundAfter is how old the values must be for the app coming back to read them again; 1 minute when 0.
	ForegroundAfter time.Duration
	// ReadyTimeout is how long [Experiments.Ready] waits for the first read at most; 3 s when 0.
	ReadyTimeout time.Duration
}

type keptValues struct {
	DeviceID string                `json:"device_id"`
	UserID   string                `json:"user_id,omitempty"`
	Version  string                `json:"version"`
	Features map[string]Evaluation `json:"features"`
}

// A read whose answer comes after the context changed is made again, at most this many times.
const maxReads = 5

// Experiments are feature flags, remote config and A/B tests with a client key (vvpk_…): a command-line tool, a
// desktop app. The API evaluates the rules and answers only this device's values; the rules never reach it.
//
// The values kept from the last run are served at once (if they were this device's and this user's), then read from
// the API: on start, every RefreshInterval (5 min), when the app comes back after ForegroundAfter (1 min), when the user
// or the attributes change, and on [Experiments.Refresh]. A read that fails keeps the values held. A read whose answer
// comes after the user or the attributes changed is made again, and a change of user drops the values held at once
// (the getters give their fallback) until the new user's are read. Reading an experiment's value reports the device's
// exposure once per variant, which is what the experiment's results count.
//
// Experiments are safe for use by many goroutines.
type Experiments struct {
	client  *Client
	options ExperimentsOptions

	mu       sync.RWMutex
	features map[string]Evaluation
	version  string
	user     string
	readAt   time.Time
	revision int
	exposed  map[string]struct{}
	readFrom uint64

	changes listeners[func(changed []string)]
	loading flight
	started chan struct{}
	stop    chan struct{}
	stops   []func()
	once    sync.Once
}

// NewExperiments starts reading client's values: the values kept from last time at once, then the API's. It fails
// only for a server key, which evaluates with [LocalExperiments] instead.
func NewExperiments(client *Client, options ExperimentsOptions) (*Experiments, error) {
	if client.KeyKind() != KeyClient {
		return nil, errors.New("viaveritas: Experiments takes a client key (vvpk_…); a server key evaluates with LocalExperiments")
	}
	options.RefreshInterval = orDefault(options.RefreshInterval, 5*time.Minute)
	options.ForegroundAfter = orDefault(options.ForegroundAfter, time.Minute)
	options.ReadyTimeout = orDefault(options.ReadyTimeout, 3*time.Second)
	e := &Experiments{
		client:   client,
		options:  options,
		features: map[string]Evaluation{},
		user:     client.UserID(),
		exposed:  map[string]struct{}{},
		started:  make(chan struct{}),
		stop:     make(chan struct{}),
	}

	e.restore()
	e.stops = append(e.stops,
		client.OnContextChange(func() {
			e.forgetOtherUser()
			go e.Refresh(context.Background())
		}),
		client.OnForeground(func() {
			e.mu.RLock()
			stale := time.Since(e.readAt) > e.options.ForegroundAfter
			e.mu.RUnlock()
			if stale {
				go e.Refresh(context.Background())
			}
		}),
	)
	every(options.RefreshInterval, e.stop, func() { e.Refresh(context.Background()) })
	go func() {
		e.Refresh(context.Background())
		close(e.started)
	}()
	return e, nil
}

// Ready waits for the first read of the values, at most ReadyTimeout (3 s) and no longer than ctx; the values kept
// from last time serve meanwhile.
func (e *Experiments) Ready(ctx context.Context) {
	within(ctx, e.started, e.options.ReadyTimeout)
}

// Refresh reads the values again now, and returns once read (or failed: the values held stay), or when ctx ends. A
// read already under way is waited for, not repeated, unless it began before the user or the attributes changed.
func (e *Experiments) Refresh(ctx context.Context) {
	want := e.client.contextGeneration()
	e.loading.do(ctx, e.load)
	e.mu.RLock()
	behind := e.readFrom < want
	e.mu.RUnlock()
	if behind && ctx.Err() == nil {
		e.loading.do(ctx, e.load)
	}
}

func (e *Experiments) load() {
	for range maxReads {
		context_, generation := e.client.contextAt()
		e.mu.Lock()
		e.readFrom = generation
		e.mu.Unlock()
		response, err := e.client.Request(context.Background(), http.MethodPost, "experiments/v1/evaluate", RequestOptions{Body: map[string]any{"context": context_}})
		if err != nil {
			e.client.logger.Warn("viaveritas: could not read the feature values; keeping those held", "error", err)
			return
		}
		var body struct {
			Version  string                `json:"version"`
			Features map[string]Evaluation `json:"features"`
		}
		if err := json.Unmarshal(response.Body, &body); err != nil || body.Features == nil {
			e.client.logger.Warn("viaveritas: the feature values couldn't be read; keeping those held", "error", err)
			return
		}
		user, _ := context_["user_id"].(string)
		if !e.applyRead(body.Features, body.Version, user, generation) {
			continue
		}

		kept, err := json.Marshal(keptValues{DeviceID: context_["device_id"].(string), UserID: user, Version: body.Version, Features: body.Features})
		if err == nil {
			err = e.client.storage.Set(e.client.StorageKey("experiments"), string(kept))
		}
		if err != nil {
			e.client.logger.Warn("viaveritas: could not keep the feature values", "error", err)
		}
		return
	}
	e.client.logger.Warn("viaveritas: the user or the attributes kept changing during each read; keeping the values held")
}

// applyRead serves a read's values unless the context changed since the read began.
func (e *Experiments) applyRead(features map[string]Evaluation, version, user string, generation uint64) bool {
	e.mu.Lock()
	if e.client.contextGeneration() != generation {
		e.mu.Unlock()
		return false
	}
	e.readAt = time.Now()
	e.user = user
	changed := e.replace(features, version)
	e.mu.Unlock()
	e.tell(changed)
	return true
}

// forgetOtherUser drops the values held once the user they were read for is no longer the client's.
func (e *Experiments) forgetOtherUser() {
	user := e.client.UserID()
	e.mu.Lock()
	if user == e.user {
		e.mu.Unlock()
		return
	}
	e.user = user
	changed := e.replace(map[string]Evaluation{}, "")
	e.mu.Unlock()
	e.tell(changed)
}

// restore serves the values kept from the last run, if they were this device's and this user's.
func (e *Experiments) restore() {
	saved, ok, err := e.client.storage.Get(e.client.StorageKey("experiments"))
	if err != nil || !ok {
		if err != nil {
			e.client.logger.Warn("viaveritas: could not read the values kept", "error", err)
		}
		return
	}
	var kept keptValues
	if err := json.Unmarshal([]byte(saved), &kept); err != nil {
		e.client.logger.Warn("viaveritas: could not read the values kept", "error", err)
		return
	}
	if kept.DeviceID == e.client.DeviceID() && kept.UserID == e.client.UserID() && kept.Features != nil {
		e.mu.Lock()
		changed := e.replace(kept.Features, kept.Version)
		e.mu.Unlock()
		e.tell(changed)
	}
}

// replace holds new values and answers the keys that changed; the caller holds the lock.
func (e *Experiments) replace(features map[string]Evaluation, version string) []string {
	var changed []string
	for key, it := range features {
		if before, ok := e.features[key]; !ok || CanonicalJSON(before) != CanonicalJSON(it) {
			changed = append(changed, key)
		}
	}
	for key := range e.features {
		if _, ok := features[key]; !ok {
			changed = append(changed, key)
		}
	}
	e.features = features
	e.version = version
	if len(changed) > 0 {
		e.revision++
	}
	sort.Strings(changed)
	return changed
}

func (e *Experiments) tell(changed []string) {
	if len(changed) > 0 {
		e.changes.each(e.client.logger, func(listener func([]string)) { listener(changed) })
	}
}

// Evaluation is a feature's value and why, as the API last answered it; ok is false when it doesn't serve the
// feature. Reading it reports no exposure.
func (e *Experiments) Evaluation(key string) (Evaluation, bool) {
	e.mu.RLock()
	defer e.mu.RUnlock()
	evaluation, ok := e.features[key]
	return evaluation, ok
}

// All is every feature's value, by key. Reading it reports no exposure.
func (e *Experiments) All() map[string]any {
	e.mu.RLock()
	defer e.mu.RUnlock()
	out := make(map[string]any, len(e.features))
	for key, it := range e.features {
		out[key] = it.Value
	}
	return out
}

// Version is the version of the rules the values were evaluated with; "" before the first read.
func (e *Experiments) Version() string {
	e.mu.RLock()
	defer e.mu.RUnlock()
	return e.version
}

// Revision counts the times the values changed: a cheap way to know whether to read them again.
func (e *Experiments) Revision() int {
	e.mu.RLock()
	defer e.mu.RUnlock()
	return e.revision
}

func (e *Experiments) read(key string) any {
	e.mu.Lock()
	evaluation, ok := e.features[key]
	report := false
	if ok && evaluation.Reason == ReasonExperiment && evaluation.ExperimentID != "" && evaluation.Variant != "" {
		seen := key + ":" + evaluation.ExperimentID + ":" + evaluation.Variant
		if _, done := e.exposed[seen]; !done {
			e.exposed[seen] = struct{}{}
			report = true
		}
	}
	e.mu.Unlock()
	if report {
		e.client.Enqueue(eventsRoute, merge(exposureEvent(key, evaluation), eventDevice(e.client.Attributes())))
	}
	return evaluation.Value
}

// GetBool is a feature's value for this device as yes or no; fallback when it is missing or of another type. An
// experiment's value reports the device's exposure once per variant.
func (e *Experiments) GetBool(key string, fallback bool) bool {
	return asBool(e.read(key), fallback)
}

// GetString is a feature's value as text; fallback when it is missing or of another type.
func (e *Experiments) GetString(key string, fallback string) string {
	return asString(e.read(key), fallback)
}

// GetFloat is a feature's value as a number; fallback when it is missing or of another type.
func (e *Experiments) GetFloat(key string, fallback float64) float64 {
	return asFloat(e.read(key), fallback)
}

// GetInt is a feature's value as a whole number, cut toward zero (2.7 is 2); fallback when it is missing or of
// another type.
func (e *Experiments) GetInt(key string, fallback int) int {
	return asInt(e.read(key), fallback)
}

// GetJSON is a feature's value as any JSON value (map[string]any, []any, string, float64, bool), as it is; fallback
// when it is missing or nil.
func (e *Experiments) GetJSON(key string, fallback any) any {
	return asJSON(e.read(key), fallback)
}

// OnChange calls listener with the keys whose values changed, after each read that changed any, until the function it
// answers is called.
func (e *Experiments) OnChange(listener func(changed []string)) (stop func()) {
	return e.changes.add(listener)
}

// Track queues one of the device's events, what metrics count: a purchase, a sign-up. name is 1 to 128 characters;
// [WithAmount] and [WithProperties] add to it.
func (e *Experiments) Track(name string, options ...TrackOption) error {
	event, err := trackEvent(name, options)
	if err != nil {
		return err
	}
	e.client.Enqueue(eventsRoute, merge(event, eventDevice(e.client.Attributes())))
	return nil
}

// Identify says who uses the device ("" when they sign out): it sets the client's user, whose values are read again,
// and tells the API, which then counts the user's devices together.
func (e *Experiments) Identify(userID string) {
	e.client.SetUserID(userID)
	if userID != "" {
		e.client.Enqueue(eventsRoute, merge(map[string]any{"type": "identify", "user_id": userID}, eventDevice(e.client.Attributes())))
	}
}

// Close stops reading the values. The client stays open: close it too ([Client.Close]) to send what waits.
func (e *Experiments) Close() {
	e.once.Do(func() {
		close(e.stop)
		for _, stop := range e.stops {
			stop()
		}
	})
}
