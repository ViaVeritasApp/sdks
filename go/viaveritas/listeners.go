package viaveritas

import (
	"log/slog"
	"sync"
)

// listeners is a set of callbacks, called in the order they were added. One that panics is logged, and the rest are
// still called: nothing a listener does fails the SDK.
type listeners[F any] struct {
	mu    sync.Mutex
	next  int
	items []listener[F]
}

type listener[F any] struct {
	id int
	fn F
}

// add adds fn, and answers a function that removes it.
func (s *listeners[F]) add(fn F) func() {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.next++
	id := s.next
	s.items = append(s.items, listener[F]{id, fn})
	return func() {
		s.mu.Lock()
		defer s.mu.Unlock()
		for i, it := range s.items {
			if it.id == id {
				s.items = append(s.items[:i:i], s.items[i+1:]...)
				return
			}
		}
	}
}

// each calls call with every listener, outside the lock, so a listener may add or remove listeners.
func (s *listeners[F]) each(logger *slog.Logger, call func(F)) {
	s.mu.Lock()
	items := append([]listener[F](nil), s.items...)
	s.mu.Unlock()
	for _, it := range items {
		func() {
			defer func() {
				if failure := recover(); failure != nil {
					logger.Error("viaveritas: a listener failed", "error", failure)
				}
			}()
			call(it.fn)
		}()
	}
}
