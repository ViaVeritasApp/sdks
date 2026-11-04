package viaveritas

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"strconv"
	"strings"
	"time"
)

// An Error is a refusal from the API, or the network failing: its status, its message_code (app.key-invalid,
// auth.insufficient-perk…), and how long it asked to wait when it was throttled.
//
// Only [Client.Request] returns it. Features log it and keep the values they hold.
type Error struct {
	// Message is the API's message, or what went wrong (network: …, HTTP 502).
	Message string
	// Status is the HTTP status, or 0 when no answer came (the network, a timeout).
	Status int
	// Code is the API's message_code (app.key-invalid, app.key-restricted, auth.insufficient-perk…), or "".
	Code string
	// RetryAfter is how long the API asked to wait, from Retry-After; 0 when it didn't.
	RetryAfter time.Duration
}

func (e *Error) Error() string {
	if e.Code != "" {
		return fmt.Sprintf("viaveritas: %s (%d %s)", e.Message, e.Status, e.Code)
	}
	return fmt.Sprintf("viaveritas: %s (%d)", e.Message, e.Status)
}

// Retryable says whether it is worth sending again later: the network, a throttle (429), a timeout (408) or the
// server's own failure (5xx). A refusal isn't.
func (e *Error) Retryable() bool {
	return e.Status == 0 || e.Status == http.StatusRequestTimeout || e.Status == http.StatusTooManyRequests || e.Status >= 500
}

// A Response is what [Client.Request] answers: the status, the body (empty for a 304) and the ETag.
type Response struct {
	Status int
	Body   []byte
	ETag   string
}

// RequestOptions are what a request carries besides its route.
type RequestOptions struct {
	// Body is sent as JSON when not nil.
	Body any
	// ETag is sent as If-None-Match ("<etag>") when not empty.
	ETag string
}

func (c *Client) send(ctx context.Context, method, path string, options RequestOptions) (*Response, error) {
	ctx, cancel := context.WithTimeout(ctx, c.timeout)
	defer cancel()

	var body io.Reader
	if options.Body != nil {
		data, err := json.Marshal(options.Body)
		if err != nil {
			return nil, &Error{Message: "the body isn't JSON: " + err.Error()}
		}
		body = bytes.NewReader(data)
	}
	request, err := http.NewRequestWithContext(ctx, method, c.baseURL+"/"+strings.TrimLeft(path, "/"), body)
	if err != nil {
		return nil, &Error{Message: err.Error()}
	}
	for name, value := range c.headers {
		request.Header.Set(name, value)
	}
	if options.Body != nil {
		request.Header.Set("Content-Type", "application/json")
	}
	if options.ETag != "" {
		request.Header.Set("If-None-Match", `"`+options.ETag+`"`)
	}

	response, err := c.http.Do(request)
	if err != nil {
		return nil, &Error{Message: "network: " + err.Error()}
	}
	defer response.Body.Close()
	etag := response.Header.Get("ETag")
	if response.StatusCode == http.StatusNotModified {
		return &Response{Status: response.StatusCode, ETag: etag}, nil
	}
	data, err := io.ReadAll(response.Body)
	if err != nil {
		return nil, &Error{Message: "network: " + err.Error()}
	}
	if response.StatusCode >= 200 && response.StatusCode < 300 {
		return &Response{Status: response.StatusCode, Body: data, ETag: etag}, nil
	}

	var refusal struct {
		Message     any `json:"message"`
		MessageCode any `json:"message_code"`
	}
	_ = json.Unmarshal(data, &refusal)
	failure := &Error{Message: "HTTP " + strconv.Itoa(response.StatusCode), Status: response.StatusCode}
	if text, ok := refusal.Message.(string); ok {
		failure.Message = text
	}
	if code, ok := refusal.MessageCode.(string); ok {
		failure.Code = code
	}
	if seconds, err := strconv.ParseFloat(strings.TrimSpace(response.Header.Get("Retry-After")), 64); err == nil && seconds > 0 {
		failure.RetryAfter = time.Duration(seconds * float64(time.Second))
	}
	return nil, failure
}
