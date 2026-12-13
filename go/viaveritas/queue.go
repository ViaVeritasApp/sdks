package viaveritas

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"net/http"
	"strings"
	"sync"
	"time"
	"unicode"
)

const (
	maxBatch      = 500
	maxBatchBytes = 1_000_000
	backoffFirst  = time.Second
	backoffMax    = time.Minute
	// The API dates anything older as it arrives; held longer, an event only misleads.
	oldestEvent = 7 * 24 * time.Hour
	// Events kept per route, in number and in bytes of JSON; past either a new event is dropped.
	maxQueued      = 1_000
	maxQueuedBytes = 1_000_000
	maxEventBytes  = 32 * 1024
	maxIDLength    = 255
	// Failures of the server in a row before the batch is split.
	splitAfter = 3
	// A burst of events is kept in storage once, this long after the first of them.
	saveAfter = 250 * time.Millisecond
)

var (
	batchStart = []byte(`{"events":[`)
	batchEnd   = []byte(`]}`)
)

// route is one route's events, as JSON, and how its batches are cut: at most limit events, halved while a batch is
// refused as malformed or the server keeps failing it, so the one event at fault ends up alone.
type route struct {
	events         []json.RawMessage
	bytes          int
	limit          int
	serverFailures int
	sentSinceSplit bool
	full           bool
}

// eventQueue holds the events waiting to be sent, per route: batched (500 and 1 MB a request at most), sent on an
// interval, when enough wait, and when the app leaves the screen; kept in storage so a closed app sends them next time.
// A batch the network or the server failed waits longer each time (1 s doubling to a minute, or the API's Retry-After);
// one refused as malformed is split until the event refused alone is dropped; any other refusal (a bad key) drops it.
type eventQueue struct {
	send       func(ctx context.Context, route string, body json.RawMessage) error
	storage    Storage
	storageKey string
	flushAt    int
	logger     *slog.Logger

	mu        sync.Mutex
	routes    map[string]*route
	order     []string
	failures  int
	notBefore time.Time
	flushing  chan struct{}
	saveTimer *time.Timer
	stopTimer chan struct{}
	persistMu sync.Mutex
}

// start takes back what the last run left unsent, and sends what waits every interval (none when it isn't positive).
func (q *eventQueue) start(interval time.Duration) {
	q.routes = map[string]*route{}
	if saved, ok, err := q.storage.Get(q.storageKey); err != nil {
		q.logger.Warn("viaveritas: could not read the events left unsent", "error", err)
	} else if ok {
		q.restore(saved)
	}
	if interval > 0 {
		q.stopTimer = make(chan struct{})
		go func(stop chan struct{}) {
			ticker := time.NewTicker(interval)
			defer ticker.Stop()
			for {
				select {
				case <-ticker.C:
					q.flush(context.Background(), false)
				case <-stop:
					return
				}
			}
		}(q.stopTimer)
	}
}

// restore queues the events kept, the oldest first, leaving out those the API wouldn't take, too old, or past the
// route's limits.
func (q *eventQueue) restore(saved string) {
	var parsed map[string][]json.RawMessage
	if err := json.Unmarshal([]byte(saved), &parsed); err != nil {
		q.logger.Warn("viaveritas: could not read the events left unsent", "error", err)
		return
	}
	oldest := time.Now().Add(-oldestEvent)
	dropped := 0
	for name, events := range parsed {
		for _, raw := range events {
			var event map[string]any
			decoder := json.NewDecoder(bytes.NewReader(raw))
			decoder.UseNumber()
			if decoder.Decode(&event) != nil || event == nil {
				dropped++
				continue
			}
			if stamp, isText := event["timestamp"].(string); isText {
				if at, err := time.Parse(time.RFC3339Nano, stamp); err == nil && at.Before(oldest) {
					continue
				}
			}
			data, err := encodeEvent(event)
			if err != nil {
				dropped++
				continue
			}
			if added, _ := q.add(name, data); !added {
				dropped++
			}
		}
	}
	if dropped > 0 {
		q.logger.Warn("viaveritas: some events left unsent were dropped", "events", dropped)
	}
}

// add puts an event at the end of its route's queue, unless the route is full; first is the first refusal since the
// route last had room. The caller holds the lock or nothing else runs yet.
func (q *eventQueue) add(name string, data json.RawMessage) (added, first bool) {
	r := q.routes[name]
	if r == nil {
		r = &route{limit: maxBatch}
		q.routes[name] = r
		q.order = append(q.order, name)
	}
	if len(r.events) >= maxQueued || r.bytes+len(data) > maxQueuedBytes {
		first = !r.full
		r.full = true
		return false, first
	}
	r.full = false
	r.events = append(r.events, data)
	r.bytes += len(data)
	return true, false
}

func (q *eventQueue) size() int {
	total := 0
	for _, it := range q.routes {
		total += len(it.events)
	}
	return total
}

// push queues an event the API would take, or drops it with a warning.
func (q *eventQueue) push(name string, event map[string]any) {
	data, err := encodeEvent(event)
	if err != nil {
		q.logger.Warn("viaveritas: event dropped", "route", name, "reason", err)
		return
	}
	q.mu.Lock()
	added, first := q.add(name, data)
	full := q.size() >= q.flushAt
	q.mu.Unlock()
	if first {
		q.logger.Warn("viaveritas: the events waiting are at their limit; new ones are dropped until there is room", "route", name)
	}
	if !added {
		return
	}
	q.save()
	if full {
		go q.flush(context.Background(), false)
	}
}

// flush sends what waits, a batch at a time, and returns once done or stopped by a failure. One flush runs at a time:
// a second waits for the first. While a failed batch waits to be tried again nothing is sent, unless now is true (the
// app leaving, closing).
func (q *eventQueue) flush(ctx context.Context, now bool) {
	q.mu.Lock()
	if running := q.flushing; running != nil {
		q.mu.Unlock()
		select {
		case <-running:
		case <-ctx.Done():
		}
		return
	}
	if !now && time.Now().Before(q.notBefore) {
		q.mu.Unlock()
		return
	}
	done := make(chan struct{})
	q.flushing = done
	q.mu.Unlock()

	q.drainSafely(ctx)

	q.mu.Lock()
	q.flushing = nil
	q.mu.Unlock()
	close(done)
	q.save()
}

func (q *eventQueue) drainSafely(ctx context.Context) {
	defer func() {
		if failure := recover(); failure != nil {
			q.logger.Error("viaveritas: sending the events failed", "error", failure)
		}
	}()
	q.drain(ctx)
}

func (q *eventQueue) drain(ctx context.Context) {
	q.mu.Lock()
	names := append([]string(nil), q.order...)
	q.mu.Unlock()
	for _, name := range names {
		for {
			q.mu.Lock()
			r := q.routes[name]
			if len(r.events) == 0 {
				r.limit = maxBatch
				q.mu.Unlock()
				break
			}
			body, count := r.next()
			q.mu.Unlock()

			err := q.sendSafely(ctx, name, body)

			q.mu.Lock()
			stop := q.answer(name, r, count, err)
			q.mu.Unlock()
			if stop {
				return
			}
		}
	}
}

// sendSafely is send, with a panic in it taken as a body that couldn't be sent.
func (q *eventQueue) sendSafely(ctx context.Context, name string, body json.RawMessage) (err error) {
	defer func() {
		if failure := recover(); failure != nil {
			err = &Error{Message: fmt.Sprint("the batch couldn't be sent: ", failure), local: true}
		}
	}()
	return q.send(ctx, name, body)
}

// answer settles a batch of count events from the front of r by how its send ended; stop is true when the queue must
// wait before sending again. The caller holds the lock.
func (q *eventQueue) answer(name string, r *route, count int, err error) (stop bool) {
	if err == nil {
		r.remove(count)
		q.failures = 0
		q.notBefore = time.Time{}
		r.serverFailures = 0
		r.sentSinceSplit = true
		if len(r.events) == 0 {
			r.limit = maxBatch
		}
		return false
	}

	var failure *Error
	if !errors.As(err, &failure) {
		failure = &Error{Message: err.Error()}
	}
	switch {
	case failure.local || failure.Status == http.StatusBadRequest || failure.Status == http.StatusRequestEntityTooLarge:
		if count > 1 {
			r.limit = (count + 1) / 2
			q.logger.Warn("viaveritas: events refused, sending them in smaller batches", "route", name, "events", count, "error", failure)
			return false
		}
		r.remove(1)
		r.limit = maxBatch
		q.logger.Error("viaveritas: an event refused and dropped", "route", name, "error", failure)
		return false
	case failure.Retryable():
		q.failures++
		wait := failure.RetryAfter
		if wait <= 0 {
			wait = backoff(q.failures)
		}
		q.notBefore = time.Now().Add(min(wait, maxRetryAfter))
		if failure.Status >= 500 {
			q.serverFailed(name, r, count)
		}
		q.logger.Warn("viaveritas: events not sent, trying again later", "route", name, "error", failure)
		return true
	}
	r.remove(count)
	r.limit = maxBatch
	q.logger.Error("viaveritas: events refused and dropped", "route", name, "events", count, "error", failure)
	return false
}

// serverFailed counts a 5xx of the batch at the front: three in a row split it, and the one event a split left goes once
// other events got through since the split began (the API is up); else the API looks down and it waits.
func (q *eventQueue) serverFailed(name string, r *route, count int) {
	r.serverFailures++
	if r.serverFailures < splitAfter {
		return
	}
	r.serverFailures = 0
	switch {
	case count > 1:
		if r.limit >= maxBatch {
			r.sentSinceSplit = false
		}
		r.limit = (count + 1) / 2
	case r.limit < maxBatch && r.sentSinceSplit:
		r.remove(1)
		r.limit = maxBatch
		q.logger.Error("viaveritas: an event the server failed again and again was dropped", "route", name)
	default:
		r.limit = maxBatch
	}
}

// backoff is 1 s doubling with each failure, up to a minute.
func backoff(failures int) time.Duration {
	return min(backoffMax, backoffFirst<<min(max(failures-1, 0), 6))
}

// next is the batch at the front: at most its limit of events and 1 MB of body, the body as the route takes it.
func (r *route) next() (body json.RawMessage, count int) {
	limit := min(maxBatch, max(r.limit, 1))
	size := len(batchStart) + len(batchEnd)
	for count < len(r.events) && count < limit {
		extra := len(r.events[count])
		if count > 0 {
			extra++
		}
		if count > 0 && size+extra > maxBatchBytes {
			break
		}
		size += extra
		count++
	}
	out := make([]byte, 0, size)
	out = append(out, batchStart...)
	for i, event := range r.events[:count] {
		if i > 0 {
			out = append(out, ',')
		}
		out = append(out, event...)
	}
	return append(out, batchEnd...), count
}

func (r *route) remove(count int) {
	count = min(count, len(r.events))
	for _, it := range r.events[:count] {
		r.bytes -= len(it)
	}
	if count == len(r.events) {
		r.events = nil
		r.bytes = 0
		return
	}
	r.events = append([]json.RawMessage(nil), r.events[count:]...)
}

// encodeEvent is an event as the API takes it, as JSON: one without a device_id of 1 to 255 characters, that can't be
// written as JSON, or over 32 KB is refused; a user_id that isn't 1 to 255 characters is left out.
func encodeEvent(event map[string]any) (json.RawMessage, error) {
	if _, ok := validDeviceID(event["device_id"]); !ok {
		return nil, errors.New("its device_id isn't text of 1 to 255 characters")
	}
	if user, present := event["user_id"]; present {
		if text, isText := user.(string); !isText || text == "" || textLength(text) > maxIDLength {
			delete(event, "user_id")
		}
	}
	var out bytes.Buffer
	encoder := json.NewEncoder(&out)
	encoder.SetEscapeHTML(false)
	if err := encoder.Encode(event); err != nil {
		return nil, fmt.Errorf("it can't be written as JSON: %w", err)
	}
	data := bytes.TrimSuffix(out.Bytes(), []byte("\n"))
	if len(data) > maxEventBytes {
		return nil, errors.New("it is over 32 KB")
	}
	return data, nil
}

// validDeviceID is a device id as the API takes it, trimmed: text of 1 to 255 characters once trimmed.
func validDeviceID(value any) (string, bool) {
	text, isText := value.(string)
	if !isText {
		return "", false
	}
	trimmed := jsTrim(text)
	if length := textLength(trimmed); length == 0 || length > maxIDLength {
		return "", false
	}
	return trimmed, true
}

// jsTrim is JavaScript's String.prototype.trim.
func jsTrim(text string) string {
	return strings.TrimFunc(text, func(r rune) bool { return (unicode.IsSpace(r) && r != 0x85) || r == 0xFEFF })
}

// save keeps the queue in storage a moment after it changes, once for a burst of events.
func (q *eventQueue) save() {
	q.mu.Lock()
	defer q.mu.Unlock()
	if q.saveTimer != nil {
		return
	}
	q.saveTimer = time.AfterFunc(saveAfter, q.persist)
}

func (q *eventQueue) persist() {
	q.persistMu.Lock()
	defer q.persistMu.Unlock()
	q.mu.Lock()
	if q.saveTimer != nil {
		q.saveTimer.Stop()
		q.saveTimer = nil
	}
	waiting := map[string][]json.RawMessage{}
	for name, r := range q.routes {
		if len(r.events) > 0 {
			waiting[name] = append([]json.RawMessage(nil), r.events...)
		}
	}
	q.mu.Unlock()

	var err error
	if len(waiting) > 0 {
		var data []byte
		if data, err = json.Marshal(waiting); err == nil {
			err = q.storage.Set(q.storageKey, string(data))
		}
	} else {
		err = q.storage.Remove(q.storageKey)
	}
	if err != nil {
		q.logger.Warn("viaveritas: could not keep the events not sent yet", "error", err)
	}
}

// stop ends the interval, sends what waits (unless a failed batch waits to be tried again) and keeps what couldn't be
// sent for the next start.
func (q *eventQueue) stop(ctx context.Context) {
	q.mu.Lock()
	if q.stopTimer != nil {
		close(q.stopTimer)
		q.stopTimer = nil
	}
	q.mu.Unlock()
	q.flush(ctx, false)
	q.persist()
}
