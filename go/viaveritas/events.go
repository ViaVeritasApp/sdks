package viaveritas

import (
	"context"
	"errors"
	"math"
	"regexp"
	"sort"
	"strings"
	"sync"
	"time"
)

// eventsRoute is where experiments' events go.
const eventsRoute = "experiments/v1/events"

// A TrackOption adds to a tracked event: [WithAmount], [WithProperties].
type TrackOption func(event map[string]any)

// WithAmount gives a tracked event its amount: what Sum and Average metrics add up (a purchase's total). One that isn't
// finite is left out.
func WithAmount(amount float64) TrackOption {
	return func(event map[string]any) {
		if !math.IsNaN(amount) && !math.IsInf(amount, 0) {
			event["amount"] = amount
		}
	}
}

// WithProperties gives a tracked event its properties: the first 50 by name that the API takes, each name 1 to 64
// characters and each value text (up to 1024 characters), a finite number, yes or no, or nil; any other is left out.
func WithProperties(properties map[string]any) TrackOption {
	return func(event map[string]any) {
		names := make([]string, 0, len(properties))
		for name := range properties {
			names = append(names, name)
		}
		sort.Strings(names)
		kept := map[string]any{}
		for _, name := range names {
			if len(kept) == maxProperties {
				break
			}
			if length := textLength(name); length == 0 || length > maxPropertyName {
				continue
			}
			if value, ok := propertyValue(properties[name]); ok {
				kept[name] = value
			}
		}
		if len(kept) > 0 {
			event["properties"] = kept
		}
	}
}

const (
	maxProperties   = 50
	maxPropertyName = 64
)

func propertyValue(value any) (any, bool) {
	switch it := value.(type) {
	case nil, bool:
		return it, true
	case string:
		return it, textLength(it) <= maxText
	}
	if number, ok := toNumber(value); ok && !math.IsNaN(number) && !math.IsInf(number, 0) {
		return number, true
	}
	return nil, false
}

func trackEvent(name string, options []TrackOption) (map[string]any, error) {
	if length := textLength(name); length == 0 || length > 128 {
		return nil, errors.New("viaveritas: an event name is 1 to 128 characters")
	}
	event := map[string]any{"type": "track", "name": name}
	for _, option := range options {
		option(event)
	}
	return event, nil
}

var countryCode = regexp.MustCompile(`^[A-Za-z]{2}$`)

// eventDevice is what an event says of the device: only the fields the API takes, each within its length.
func eventDevice(attributes Attributes) map[string]any {
	out := map[string]any{}
	for name, limit := range map[string]int{"platform": 32, "app_version": 64, "os_version": 64, "language": 16} {
		if text, ok := attributes[name].(string); ok && text != "" && textLength(text) <= limit {
			out[name] = text
		}
	}
	if country, ok := attributes["country"].(string); ok && countryCode.MatchString(country) {
		out["country"] = strings.ToUpper(country)
	}
	return out
}

func exposureEvent(feature string, evaluation Evaluation) map[string]any {
	event := map[string]any{"type": "exposure", "feature": feature, "value": evaluation.Value}
	if evaluation.RuleID != "" {
		event["rule_id"] = evaluation.RuleID
	}
	if evaluation.ExperimentID != "" {
		event["experiment_id"] = evaluation.ExperimentID
	}
	if evaluation.Variant != "" {
		event["variant"] = evaluation.Variant
	}
	return event
}

func merge(maps ...map[string]any) map[string]any {
	out := map[string]any{}
	for _, it := range maps {
		for name, value := range it {
			out[name] = value
		}
	}
	return out
}

// The typed getters' reading: a value of another type, missing or nil gives the fallback.

func asBool(value any, fallback bool) bool {
	if it, ok := value.(bool); ok {
		return it
	}
	return fallback
}

func asString(value any, fallback string) string {
	if it, ok := value.(string); ok {
		return it
	}
	return fallback
}

func asFloat(value any, fallback float64) float64 {
	if it, ok := value.(float64); ok && !math.IsNaN(it) && !math.IsInf(it, 0) {
		return it
	}
	return fallback
}

// asInt cuts a number toward zero (2.7 is 2); one past an int's range gives the fallback.
func asInt(value any, fallback int) int {
	number := math.Trunc(asFloat(value, float64(fallback)))
	if number >= math.MaxInt64 || number < math.MinInt64 {
		return fallback
	}
	return int(number)
}

func asJSON(value any, fallback any) any {
	if value == nil {
		return fallback
	}
	return value
}

// flight runs one load at a time: a second caller waits for the first's to end.
type flight struct {
	mu   sync.Mutex
	done chan struct{}
}

// do runs work unless it is running already, and waits for it or for ctx. work runs to its end whatever ctx does, so
// one caller giving up never cuts another's load short.
func (f *flight) do(ctx context.Context, work func()) {
	f.mu.Lock()
	if f.done == nil {
		done := make(chan struct{})
		f.done = done
		go func() {
			work()
			f.mu.Lock()
			f.done = nil
			f.mu.Unlock()
			close(done)
		}()
	}
	done := f.done
	f.mu.Unlock()
	select {
	case <-done:
	case <-ctx.Done():
	}
}

// within waits for started, at most timeout, and no longer than ctx.
func within(ctx context.Context, started <-chan struct{}, timeout time.Duration) {
	timer := time.NewTimer(timeout)
	defer timer.Stop()
	select {
	case <-started:
	case <-timer.C:
	case <-ctx.Done():
	}
}

// every calls work each interval until stop is closed; never when interval isn't positive.
func every(interval time.Duration, stop <-chan struct{}, work func()) {
	if interval <= 0 {
		return
	}
	go func() {
		ticker := time.NewTicker(interval)
		defer ticker.Stop()
		for {
			select {
			case <-ticker.C:
				work()
			case <-stop:
				return
			}
		}
	}()
}

func orDefault(value, fallback time.Duration) time.Duration {
	if value == 0 {
		return fallback
	}
	return value
}
