package viaveritas

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"net/http"
	"strings"
	"sync"
)

// The API as the tests stand it up: an http.RoundTripper that answers from a handler and remembers every request.

type seenRequest struct {
	Method string
	URL    string
	Header http.Header
	Body   map[string]any
}

type answer struct {
	Status int
	Body   any
	Header map[string]string
}

type fakeAPI struct {
	mu      sync.Mutex
	seen    []seenRequest
	handle  func(request seenRequest) answer
	offline bool
}

func newFakeAPI(handle func(request seenRequest) answer) *fakeAPI {
	return &fakeAPI{handle: handle}
}

func (f *fakeAPI) RoundTrip(request *http.Request) (*http.Response, error) {
	f.mu.Lock()
	offline, handle := f.offline, f.handle
	f.mu.Unlock()
	if offline {
		return nil, errors.New("offline")
	}
	seen := seenRequest{Method: request.Method, URL: request.URL.String(), Header: request.Header.Clone()}
	if request.Body != nil {
		data, _ := io.ReadAll(request.Body)
		_ = json.Unmarshal(data, &seen.Body)
	}
	f.mu.Lock()
	f.seen = append(f.seen, seen)
	f.mu.Unlock()

	reply := handle(seen)
	response := &http.Response{StatusCode: reply.Status, Header: http.Header{}, Body: io.NopCloser(strings.NewReader("")), Request: request}
	for name, value := range reply.Header {
		response.Header.Set(name, value)
	}
	if reply.Status != http.StatusNotModified && reply.Body != nil {
		data, _ := json.Marshal(reply.Body)
		response.Body = io.NopCloser(bytes.NewReader(data))
	}
	return response, nil
}

func (f *fakeAPI) http() *http.Client {
	return &http.Client{Transport: f}
}

func (f *fakeAPI) requests() []seenRequest {
	f.mu.Lock()
	defer f.mu.Unlock()
	return append([]seenRequest(nil), f.seen...)
}

func (f *fakeAPI) last() seenRequest {
	all := f.requests()
	return all[len(all)-1]
}

func (f *fakeAPI) count(suffix string) int {
	total := 0
	for _, it := range f.requests() {
		if strings.HasSuffix(it.URL, suffix) {
			total++
		}
	}
	return total
}

// events are every event sent, in order.
func (f *fakeAPI) events() []map[string]any {
	var out []map[string]any
	for _, it := range f.requests() {
		if !strings.HasSuffix(it.URL, "/events") {
			continue
		}
		for _, event := range it.Body["events"].([]any) {
			out = append(out, event.(map[string]any))
		}
	}
	return out
}

func quiet() *slog.Logger {
	return slog.New(slog.NewTextHandler(io.Discard, nil))
}
