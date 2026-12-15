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

// LocalExperimentsOptions are how [LocalExperiments] keeps its rules. Every field may be left out.
type LocalExperimentsOptions struct {
	// RefreshInterval is how often the rules are downloaded again (with If-None-Match, so unchanged rules cost a 304);
	// 30 s when 0, never by time when negative.
	RefreshInterval time.Duration
	// ReadyTimeout is how long [LocalExperiments.Ready] waits for the first download at most; 5 s when 0.
	ReadyTimeout time.Duration
}

// Devices told to the API today, so each counts once toward the month's devices; forgotten past this many.
const seenMax = 50_000

// LocalExperiments are feature flags, remote config and A/B tests on a server, with a server key (vvsk_…): the app's
// rules are downloaded (on start, then every RefreshInterval, 30 s) and every device's values decided here, with no
// request per read. A download that fails keeps the rules held.
//
// Each read names the device it is for: [Attributes] with its device_id, and its user_id and whatever else the rules
// read. Reading a value counts the device once a UTC day toward the month's devices (one identify event), and an
// experiment's value reports the device's exposure once per variant.
//
// The device_id must be an id the app's server issued or authenticated, never one a request makes up: each new one
// counts toward the organization's monthly devices. A device whose device_id isn't text of 1 to 255 characters is
// evaluated, but nothing is counted or sent for it.
//
// LocalExperiments are safe for use by many goroutines.
type LocalExperiments struct {
	client  *Client
	options LocalExperimentsOptions

	mu       sync.RWMutex
	ruleset  *Ruleset
	version  string
	revision int

	seenMu  sync.Mutex
	exposed map[string]struct{}
	seen    map[string]struct{}
	seenDay string

	changes listeners[func(changed []string)]
	loading flight
	started chan struct{}
	stop    chan struct{}
	once    sync.Once
}

// NewLocalExperiments starts downloading client's rules. It fails only for a client key: a server key never ships in
// an app, and a client key reads its values with [Experiments].
func NewLocalExperiments(client *Client, options LocalExperimentsOptions) (*LocalExperiments, error) {
	if client.KeyKind() != KeyServer {
		return nil, errors.New("viaveritas: LocalExperiments takes a server key (vvsk_…); never ship one in an app")
	}
	options.RefreshInterval = orDefault(options.RefreshInterval, 30*time.Second)
	options.ReadyTimeout = orDefault(options.ReadyTimeout, 5*time.Second)
	l := &LocalExperiments{
		client:  client,
		options: options,
		exposed: map[string]struct{}{},
		seen:    map[string]struct{}{},
		started: make(chan struct{}),
		stop:    make(chan struct{}),
	}
	every(options.RefreshInterval, l.stop, func() { l.Refresh(context.Background()) })
	go func() {
		l.Refresh(context.Background())
		close(l.started)
	}()
	return l, nil
}

// Ready waits for the first download of the rules, at most ReadyTimeout (5 s) and no longer than ctx. Until the rules
// arrive every read gives its fallback.
func (l *LocalExperiments) Ready(ctx context.Context) {
	within(ctx, l.started, l.options.ReadyTimeout)
}

// Refresh downloads the rules again now, and returns once done (or failed: the rules held stay), or when ctx ends. A
// download already under way is waited for, not repeated.
func (l *LocalExperiments) Refresh(ctx context.Context) {
	l.loading.do(ctx, l.load)
}

func (l *LocalExperiments) load() {
	l.mu.RLock()
	held := l.version
	l.mu.RUnlock()
	response, err := l.client.Request(context.Background(), http.MethodGet, "experiments/v1/config", RequestOptions{ETag: held})
	if err != nil {
		l.client.logger.Warn("viaveritas: could not download the rules; keeping those held", "error", err)
		return
	}
	if response.Status == http.StatusNotModified || len(response.Body) == 0 {
		return
	}
	var body struct {
		Version string  `json:"version"`
		Ruleset Ruleset `json:"ruleset"`
	}
	if err := json.Unmarshal(response.Body, &body); err != nil || body.Ruleset.Format != RulesetFormat || body.Ruleset.Features == nil {
		l.client.logger.Warn("viaveritas: rules this SDK can't read; keeping those held", "error", err, "format", body.Ruleset.Format)
		return
	}

	l.mu.Lock()
	keys := map[string]struct{}{}
	if l.ruleset != nil {
		for key := range l.ruleset.Features {
			keys[key] = struct{}{}
		}
	}
	for key := range body.Ruleset.Features {
		keys[key] = struct{}{}
	}
	l.ruleset = &body.Ruleset
	l.version = body.Version
	if len(keys) > 0 {
		l.revision++
	}
	l.mu.Unlock()

	changed := make([]string, 0, len(keys))
	for key := range keys {
		changed = append(changed, key)
	}
	sort.Strings(changed)
	if len(changed) > 0 {
		l.changes.each(l.client.logger, func(listener func([]string)) { listener(changed) })
	}
}

// Current is the rules held and their version; nil before the first download.
func (l *LocalExperiments) Current() (ruleset *Ruleset, version string) {
	l.mu.RLock()
	defer l.mu.RUnlock()
	return l.ruleset, l.version
}

// Revision counts the downloads that brought new rules.
func (l *LocalExperiments) Revision() int {
	l.mu.RLock()
	defer l.mu.RUnlock()
	return l.revision
}

// Evaluate is a feature's value for a device and why, decided by the rules held (unknown before they arrive). It
// counts nothing and reports no exposure.
func (l *LocalExperiments) Evaluate(device Attributes, key string) Evaluation {
	l.mu.RLock()
	ruleset := l.ruleset
	l.mu.RUnlock()
	if ruleset == nil {
		return Evaluation{Reason: ReasonUnknown}
	}
	return EvaluateFeature(ruleset, key, device)
}

func (l *LocalExperiments) read(device Attributes, key string) any {
	evaluation := l.Evaluate(device, key)
	deviceID, ok := validDeviceID(device["device_id"])
	if !ok {
		l.client.logger.Warn("viaveritas: a device without a device_id of 1 to 255 characters is neither counted nor reported", "feature", key)
		return evaluation.Value
	}
	l.count(device, deviceID)
	if evaluation.Reason == ReasonExperiment && evaluation.ExperimentID != "" && evaluation.Variant != "" {
		seen := deviceID + ":" + key + ":" + evaluation.ExperimentID + ":" + evaluation.Variant
		l.seenMu.Lock()
		_, done := l.exposed[seen]
		if !done {
			if len(l.exposed) >= seenMax {
				l.exposed = map[string]struct{}{}
			}
			l.exposed[seen] = struct{}{}
		}
		l.seenMu.Unlock()
		if !done {
			l.client.Enqueue(eventsRoute, merge(exposureEvent(key, evaluation), l.device(device, deviceID)))
		}
	}
	return evaluation.Value
}

// count tells the API of a device once a UTC day: how a server's devices count toward the month.
func (l *LocalExperiments) count(device Attributes, deviceID string) {
	day := time.Now().UTC().Format("2006-01-02")
	l.seenMu.Lock()
	if day != l.seenDay || len(l.seen) >= seenMax {
		l.seen = map[string]struct{}{}
		l.seenDay = day
	}
	_, done := l.seen[deviceID]
	l.seen[deviceID] = struct{}{}
	l.seenMu.Unlock()
	if !done {
		l.client.Enqueue(eventsRoute, merge(map[string]any{"type": "identify"}, l.device(device, deviceID)))
	}
}

func (l *LocalExperiments) device(device Attributes, deviceID string) map[string]any {
	out := eventDevice(device)
	out["device_id"] = deviceID
	if user, ok := device["user_id"].(string); ok && user != "" && textLength(user) <= maxIDLength {
		out["user_id"] = user
	}
	return out
}

// GetBool is a feature's value for device as yes or no; fallback when it is missing or of another type.
func (l *LocalExperiments) GetBool(device Attributes, key string, fallback bool) bool {
	return asBool(l.read(device, key), fallback)
}

// GetString is a feature's value for device as text; fallback when it is missing or of another type.
func (l *LocalExperiments) GetString(device Attributes, key string, fallback string) string {
	return asString(l.read(device, key), fallback)
}

// GetFloat is a feature's value for device as a number; fallback when it is missing or of another type.
func (l *LocalExperiments) GetFloat(device Attributes, key string, fallback float64) float64 {
	return asFloat(l.read(device, key), fallback)
}

// GetInt is a feature's value for device as a whole number, cut toward zero (2.7 is 2); fallback when it is missing or
// of another type.
func (l *LocalExperiments) GetInt(device Attributes, key string, fallback int) int {
	return asInt(l.read(device, key), fallback)
}

// GetJSON is a feature's value for device as any JSON value (map[string]any, []any, string, float64, bool), as it is;
// fallback when it is missing or nil.
func (l *LocalExperiments) GetJSON(device Attributes, key string, fallback any) any {
	return asJSON(l.read(device, key), fallback)
}

// OnChange calls listener with the keys of the features in rules that were downloaded anew, until the function it
// answers is called.
func (l *LocalExperiments) OnChange(listener func(changed []string)) (stop func()) {
	return l.changes.add(listener)
}

// Track queues one of device's events, what metrics count: a purchase, a sign-up. name is 1 to 128 characters, and
// device's device_id 1 to 255; [WithAmount] and [WithProperties] add to it.
func (l *LocalExperiments) Track(device Attributes, name string, options ...TrackOption) error {
	event, err := trackEvent(name, options)
	if err != nil {
		return err
	}
	deviceID, ok := validDeviceID(device["device_id"])
	if !ok {
		return errors.New("viaveritas: an event names its device: a device_id of 1 to 255 characters is required")
	}
	l.client.Enqueue(eventsRoute, merge(event, l.device(device, deviceID)))
	return nil
}

// Close stops downloading the rules. The client stays open: close it too ([Client.Close]) to send what waits.
func (l *LocalExperiments) Close() {
	l.once.Do(func() { close(l.stop) })
}
