package viaveritas

import (
	"context"
	"encoding/json"
	"errors"
	"log/slog"
	"sync"
	"time"
)

const (
	maxBatch     = 500
	backoffFirst = time.Second
	backoffMax   = time.Minute
	// The API dates anything older as it arrives; held longer, an event only misleads.
	oldestEvent = 7 * 24 * time.Hour
	// Events kept per route; the oldest go first past it.
	maxQueued = 1_000
	// A burst of events is kept in storage once, this long after the first of them.
	saveAfter = 250 * time.Millisecond
)

// eventQueue holds the events waiting to be sent, per route: batched (500 a request at most), sent on an interval,
// when enough wait, and when the app leaves the screen; kept in storage so a closed app sends them next time. A batch
// the network or the server failed waits longer each time (1 s doubling to a minute, or the API's Retry-After); one the
// API refuses (a bad key, a malformed event) is dropped, since sending it again would only be refused again.
type eventQueue struct {
	send       func(ctx context.Context, route string, events []map[string]any) error
	storage    Storage
	storageKey string
	flushAt    int
	logger     *slog.Logger

	mu        sync.Mutex
	routes    map[string][]map[string]any
	order     []string
	failures  int
	notBefore time.Time
	flushing  chan struct{}
	saveTimer *time.Timer
	stopTimer chan struct{}
}

// start takes back what the last run left unsent, and sends what waits every interval (none when it isn't positive).
func (q *eventQueue) start(interval time.Duration) {
	q.routes = map[string][]map[string]any{}
	if saved, ok, err := q.storage.Get(q.storageKey); err != nil {
		q.logger.Warn("viaveritas: could not read the events left unsent", "error", err)
	} else if ok {
		var parsed map[string][]map[string]any
		if err := json.Unmarshal([]byte(saved), &parsed); err != nil {
			q.logger.Warn("viaveritas: could not read the events left unsent", "error", err)
		}
		oldest := time.Now().Add(-oldestEvent)
		for route, events := range parsed {
			for _, event := range events {
				if stamp, isText := event["timestamp"].(string); isText {
					if at, err := time.Parse(time.RFC3339Nano, stamp); err == nil && at.Before(oldest) {
						continue
					}
				}
				q.add(route, event)
			}
		}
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

// add puts an event at the end of its route's queue; the caller holds the lock or nothing else runs yet.
func (q *eventQueue) add(route string, event map[string]any) {
	if _, known := q.routes[route]; !known {
		q.order = append(q.order, route)
	}
	queue := append(q.routes[route], event)
	if len(queue) > maxQueued {
		queue = queue[len(queue)-maxQueued:]
	}
	q.routes[route] = queue
}

func (q *eventQueue) size() int {
	total := 0
	for _, it := range q.routes {
		total += len(it)
	}
	return total
}

func (q *eventQueue) push(route string, event map[string]any) {
	q.mu.Lock()
	q.add(route, event)
	full := q.size() >= q.flushAt
	q.mu.Unlock()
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

	q.drain(ctx)

	q.mu.Lock()
	q.flushing = nil
	q.mu.Unlock()
	close(done)
	q.save()
}

func (q *eventQueue) drain(ctx context.Context) {
	q.mu.Lock()
	routes := append([]string(nil), q.order...)
	q.mu.Unlock()
	for _, route := range routes {
		for {
			q.mu.Lock()
			queue := q.routes[route]
			if len(queue) == 0 {
				q.mu.Unlock()
				break
			}
			batch := append([]map[string]any(nil), queue[:min(maxBatch, len(queue))]...)
			q.mu.Unlock()

			err := q.send(ctx, route, batch)
			q.mu.Lock()
			if err != nil {
				var failure *Error
				if !errors.As(err, &failure) {
					failure = &Error{Message: err.Error()}
				}
				if failure.Retryable() {
					q.failures++
					wait := failure.RetryAfter
					if wait == 0 {
						wait = min(backoffMax, backoffFirst<<(q.failures-1))
					}
					q.notBefore = time.Now().Add(wait)
					q.mu.Unlock()
					q.logger.Warn("viaveritas: events not sent, trying again later", "error", failure)
					return
				}
				q.logger.Error("viaveritas: events refused and dropped", "error", failure)
			} else {
				q.failures = 0
				q.notBefore = time.Time{}
			}
			if current := q.routes[route]; len(current) >= len(batch) {
				q.routes[route] = current[len(batch):]
			} else {
				q.routes[route] = nil
			}
			q.mu.Unlock()
		}
	}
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
	q.mu.Lock()
	if q.saveTimer != nil {
		q.saveTimer.Stop()
		q.saveTimer = nil
	}
	waiting := map[string][]map[string]any{}
	for route, events := range q.routes {
		if len(events) > 0 {
			waiting[route] = events
		}
	}
	var data []byte
	var err error
	if len(waiting) > 0 {
		data, err = json.Marshal(waiting)
	}
	q.mu.Unlock()

	if err == nil {
		if data != nil {
			err = q.storage.Set(q.storageKey, string(data))
		} else {
			err = q.storage.Remove(q.storageKey)
		}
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
