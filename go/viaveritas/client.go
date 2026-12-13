package viaveritas

import (
	"context"
	"crypto/rand"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"net/http"
	"os"
	"strings"
	"sync"
	"time"
)

// Attributes describe a device to the rules: attribute names to text, a number, yes or no, or nil.
//
// There are two kinds. The built-in ones are device_id, user_id, platform, country, language, app_version and
// os_version; the SDK sets device_id and user_id itself, and for a client key the API fills platform and country when
// they are left out. Everything else, a built-in one the SDK can't know or the app's own (plan, beta_tester…), is known
// only when the app sends it.
//
// Every attribute goes to the API with each evaluation (or to the engine, with a server key). Events carry only
// platform, app_version, os_version, language and country, never the app's own attributes.
type Attributes map[string]any

// Lifecycle says when the app comes back to the screen (values are read again) and leaves it (events are sent before it
// may be stopped). A server has none; a desktop or mobile app built with Go passes its own.
type Lifecycle interface {
	// OnForeground calls listener each time the app comes back, until the function it answers is called.
	OnForeground(listener func()) (stop func())
	// OnBackground calls listener each time the app leaves the screen, until the function it answers is called.
	OnBackground(listener func()) (stop func())
}

// Options are how a [Client] is made, besides its key. Every field may be left out.
type Options struct {
	// BaseURL is the API to call; [DefaultBaseURL] when empty: the API of the channel this build was released on.
	BaseURL string
	// DeviceID is the device's id, when the app has its own; else a random UUID made on the first start and kept in
	// Storage, the same for every key. A server leaves it out and names each device in what it reads.
	DeviceID string
	// UserID is who uses the device, once known: what a rollout or an experiment by user counts. Change it with
	// [Client.SetUserID].
	UserID string
	// Attributes describe this device to the rules (see [Attributes]). Change them with [Client.SetAttributes].
	Attributes Attributes
	// Storage is where the device id, the last values and the events not sent yet are kept; [MemoryStorage] when nil.
	// A command-line tool or a desktop app passes [FileStorage].
	Storage Storage
	// Lifecycle says when the app comes and goes; none when nil (a server).
	Lifecycle Lifecycle
	// HTTPClient sends the requests; a new http.Client when nil.
	HTTPClient *http.Client
	// Headers are sent with every request: a native app's x-app-package or x-ios-bundle-id, which its key may be
	// restricted to.
	Headers map[string]string
	// FlushInterval is how long events wait at most before they are sent; 10 s when 0, and never by time when negative
	// (then only when FlushAt wait, when the app leaves, or on [Client.Flush]).
	FlushInterval time.Duration
	// FlushAt is how many events waiting send them at once; 50 when 0.
	FlushAt int
	// Timeout is how long a request may take; 10 s when 0.
	Timeout time.Duration
	// Logger is where the SDK says what went wrong; errors only, to standard error, when nil. Pass one at the debug or
	// warn level to see everything.
	Logger *slog.Logger
}

const deviceKey = "vv:device_id"

// A Client is one app's connection to ViaVeritas, shared by every feature it uses ([Experiments],
// [LocalExperiments], and those to come): its key, the device's id, what describes the device, and one queue of events
// sent in batches.
//
// Make one per app and key, and hand it to each feature. Events are queued per route and sent in batches of at most
// 500 and 1 MB: every FlushInterval (10 s), at once when FlushAt (50) wait, and when the app leaves the screen. They
// are kept in storage (at most 1000 and 1 MB per route, none older than 7 days), so a closed app sends them on its
// next start; past that a new event is dropped, never one waiting. A batch the network or the server failed is tried
// again later (1 s doubling to a minute, or as the API's Retry-After says, at most an hour). A batch the API refuses as
// malformed is split until the one event at fault, alone, is dropped; one the server fails three times running is
// split the same way. Any other refusal (a bad key) drops the batch.
//
// A Client is safe for use by many goroutines. Only [New] returns an error; after it, failures are logged and the SDK
// goes on with what it holds.
type Client struct {
	key         string
	kind        KeyKind
	environment KeyEnvironment
	baseURL     string
	storage     Storage
	logger      *slog.Logger
	http        *http.Client
	headers     map[string]string
	timeout     time.Duration
	lifecycle   Lifecycle
	queue       *eventQueue

	mu         sync.RWMutex
	device     string
	user       string
	attrs      Attributes
	generation uint64
	stops      []func()
	closed     bool
	changes    listeners[func()]
}

// New makes the app's connection and starts it: the device id is read from storage (or made and kept), and the
// events the last run left unsent are taken back.
//
// key is the app's key, from the app's Keys tab in the ViaVeritas portal: a server key (vvsk_live_…, vvsk_test_…) on a
// server, where it stays secret; a client key (vvpk_live_…, vvpk_test_…) in a tool or an app, where it is public. New
// fails only when key isn't an app key.
func New(key string, options Options) (*Client, error) {
	kind, environment, ok := ParseKey(key)
	if !ok {
		return nil, errors.New("viaveritas: the key should be an app key, vvpk_… or vvsk_…")
	}
	c := &Client{
		key:         strings.TrimSpace(key),
		kind:        kind,
		environment: environment,
		baseURL:     strings.TrimRight(options.BaseURL, "/"),
		storage:     options.Storage,
		logger:      options.Logger,
		http:        options.HTTPClient,
		timeout:     options.Timeout,
		lifecycle:   options.Lifecycle,
		device:      options.DeviceID,
		user:        options.UserID,
		attrs:       Attributes{},
	}
	if c.baseURL == "" {
		c.baseURL = DefaultBaseURL
	}
	if c.storage == nil {
		c.storage = MemoryStorage()
	}
	if c.logger == nil {
		c.logger = slog.New(slog.NewTextHandler(os.Stderr, &slog.HandlerOptions{Level: slog.LevelError}))
	}
	if c.http == nil {
		c.http = &http.Client{}
	}
	if c.timeout <= 0 {
		c.timeout = 10 * time.Second
	}
	c.headers = map[string]string{}
	for name, value := range options.Headers {
		c.headers[name] = value
	}
	c.headers["Authorization"] = "Bearer " + c.key
	c.headers["X-Viaveritas-Sdk"] = "go/" + SDKVersion
	for name, value := range options.Attributes {
		if value != nil {
			c.attrs[name] = value
		}
	}

	if c.device == "" {
		kept, ok, err := c.storage.Get(deviceKey)
		switch {
		case err != nil:
			c.device = randomID()
			c.logger.Warn("viaveritas: could not read the device id", "error", err)
		case ok && kept != "":
			c.device = kept
		default:
			c.device = randomID()
			if err := c.storage.Set(deviceKey, c.device); err != nil {
				c.logger.Warn("viaveritas: could not keep the device id", "error", err)
			}
		}
	}

	interval := options.FlushInterval
	if interval == 0 {
		interval = 10 * time.Second
	}
	flushAt := options.FlushAt
	if flushAt <= 0 {
		flushAt = 50
	}
	c.queue = &eventQueue{
		send: func(ctx context.Context, route string, body json.RawMessage) error {
			_, err := c.Request(ctx, http.MethodPost, route, RequestOptions{Body: body})
			return err
		},
		storage:    c.storage,
		storageKey: c.StorageKey("events"),
		flushAt:    flushAt,
		logger:     c.logger,
	}
	c.queue.start(interval)
	if c.lifecycle != nil {
		c.stops = append(c.stops, c.lifecycle.OnBackground(func() { go c.queue.flush(context.Background(), true) }))
	}
	return c, nil
}

// randomID is a random UUID v4.
func randomID() string {
	var b [16]byte
	_, _ = rand.Read(b[:])
	b[6] = b[6]&0x0f | 0x40
	b[8] = b[8]&0x3f | 0x80
	return fmt.Sprintf("%x-%x-%x-%x-%x", b[0:4], b[4:6], b[6:8], b[8:10], b[10:16])
}

// Key is the app's key, trimmed.
func (c *Client) Key() string { return c.key }

// KeyKind says whether the key is a client key (vvpk_) or a server key (vvsk_).
func (c *Client) KeyKind() KeyKind { return c.kind }

// Environment is the kind of the app's environment the key serves: production for a live key, development for a test
// key.
func (c *Client) Environment() KeyEnvironment { return c.environment }

// BaseURL is the API every request goes to, without a trailing slash.
func (c *Client) BaseURL() string { return c.baseURL }

// Storage is where the SDK keeps what outlives the process.
func (c *Client) Storage() Storage { return c.storage }

// Logger is where the SDK says what went wrong.
func (c *Client) Logger() *slog.Logger { return c.logger }

// DeviceID is the device's id: the app's own ([Options.DeviceID]), or the random one kept in storage.
func (c *Client) DeviceID() string {
	c.mu.RLock()
	defer c.mu.RUnlock()
	return c.device
}

// UserID is who uses the device, as last set; "" when no one is signed in.
func (c *Client) UserID() string {
	c.mu.RLock()
	defer c.mu.RUnlock()
	return c.user
}

// Attributes are what describes this device now, a copy.
func (c *Client) Attributes() Attributes {
	c.mu.RLock()
	defer c.mu.RUnlock()
	out := make(Attributes, len(c.attrs))
	for name, value := range c.attrs {
		out[name] = value
	}
	return out
}

// SetUserID sets who uses the device from now on ("" when they sign out). Every feature reads its values again for
// them. It sends nothing by itself; [Experiments.Identify] also tells the API who the user is.
func (c *Client) SetUserID(userID string) {
	c.mu.Lock()
	c.user = userID
	c.generation++
	c.mu.Unlock()
	c.emit()
}

// SetAttributes changes what describes the device: the names given are set, the others kept, and a name given nil is
// removed. Every feature reads its values again. This is how the app's own attributes (plan, beta_tester…) reach the
// rules: the SDK can't know them.
//
//	client.SetAttributes(viaveritas.Attributes{"plan": "pro", "beta_tester": true})
//	client.SetAttributes(viaveritas.Attributes{"beta_tester": nil}) // removes it
func (c *Client) SetAttributes(patch Attributes) {
	c.mu.Lock()
	next := make(Attributes, len(c.attrs)+len(patch))
	for name, value := range c.attrs {
		next[name] = value
	}
	for name, value := range patch {
		if value == nil {
			delete(next, name)
		} else {
			next[name] = value
		}
	}
	c.attrs = next
	c.generation++
	c.mu.Unlock()
	c.emit()
}

// Context is the device as the rules see it, what an evaluation sends: the attributes, with user_id when a user is
// set, and device_id.
func (c *Client) Context() Attributes {
	out, _ := c.contextAt()
	return out
}

// contextAt is the context and its generation, which every change of the user or the attributes moves on.
func (c *Client) contextAt() (Attributes, uint64) {
	c.mu.RLock()
	defer c.mu.RUnlock()
	out := make(Attributes, len(c.attrs)+2)
	for name, value := range c.attrs {
		out[name] = value
	}
	if c.user != "" {
		out["user_id"] = c.user
	}
	out["device_id"] = c.device
	return out, c.generation
}

func (c *Client) contextGeneration() uint64 {
	c.mu.RLock()
	defer c.mu.RUnlock()
	return c.generation
}

// OnContextChange calls listener after each [Client.SetUserID] and [Client.SetAttributes], until the function it
// answers is called: how a feature knows to read its values again.
func (c *Client) OnContextChange(listener func()) (stop func()) {
	return c.changes.add(listener)
}

func (c *Client) emit() {
	c.changes.each(c.logger, func(listener func()) { listener() })
}

// OnForeground calls listener each time the app comes back to the screen, as the client's [Lifecycle] tells it; never
// without one. [Client.Close] stops it too.
func (c *Client) OnForeground(listener func()) (stop func()) {
	if c.lifecycle == nil {
		return func() {}
	}
	stop = c.lifecycle.OnForeground(listener)
	c.mu.Lock()
	c.stops = append(c.stops, stop)
	c.mu.Unlock()
	return stop
}

// Request sends one request to the API with the app's key: how a feature calls its own routes. Apps don't need it.
//
// path is the route under the base URL (experiments/v1/evaluate). It answers a 2xx or a 304; anything else, the
// network included (status 0), is an [*Error].
func (c *Client) Request(ctx context.Context, method, path string, options RequestOptions) (*Response, error) {
	return c.send(ctx, method, path, options)
}

// Enqueue queues an event for a route, sent with the next batch: how a feature records its events. Apps use the
// feature's own calls instead ([Experiments.Track]).
//
// The event is stamped with the device's id, the user's id and the time, unless it carries its own, and must hold
// only the fields the route takes: the API refuses a batch with any other. One without a device_id of 1 to 255
// characters, that can't be written as JSON, or over 32 KB is dropped with a warning; a user_id that isn't 1 to 255
// characters is left out. A route holds at most 1000 events and 1 MB: past it a new event is dropped, never one
// waiting. Nothing is queued after [Client.Close].
func (c *Client) Enqueue(route string, event map[string]any) {
	c.mu.RLock()
	if c.closed {
		c.mu.RUnlock()
		return
	}
	stamped := map[string]any{"device_id": c.device, "timestamp": time.Now().UTC().Format("2006-01-02T15:04:05.000Z")}
	if c.user != "" {
		stamped["user_id"] = c.user
	}
	c.mu.RUnlock()
	for name, value := range event {
		stamped[name] = value
	}
	c.queue.push(route, stamped)
}

// Flush sends every event waiting now, without waiting for the interval, and returns once they are sent or a failure
// stops it (they stay queued for later). Nothing is sent while a failed batch waits to be tried again.
func (c *Client) Flush(ctx context.Context) {
	c.queue.flush(ctx, false)
}

// Close sends what waits and stops: a tool exiting, a server shutting down. Events that can't be sent are kept for the
// next start. Calling it again does nothing. Close each feature too ([Experiments.Close]) to stop its own timers.
func (c *Client) Close(ctx context.Context) {
	c.mu.Lock()
	if c.closed {
		c.mu.Unlock()
		return
	}
	c.closed = true
	stops := c.stops
	c.stops = nil
	c.mu.Unlock()
	for _, stop := range stops {
		stop()
	}
	c.queue.stop(ctx)
}

// StorageKey is a storage key of this app's key, vv:<the key's first 14 characters>:<name>, so two apps (or two
// environments) on one device never share their state.
func (c *Client) StorageKey(name string) string {
	head := c.key
	if len(head) > 14 {
		head = head[:14]
	}
	return "vv:" + head + ":" + name
}
