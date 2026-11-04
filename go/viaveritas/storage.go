package viaveritas

import (
	"encoding/json"
	"os"
	"path/filepath"
	"sync"
)

// Storage is where the SDK keeps what outlives the process: the device id, the last values, events not sent yet.
//
// Passed in through [Options.Storage]. Its keys are the SDK's own (vv:device_id, and vv:<the key's first 14
// characters>:<name> for the rest), so it can share a store with the app. A storage that fails never fails the SDK:
// what it couldn't keep is lost at the end of the process.
type Storage interface {
	// Get answers the value kept under key; ok is false when there is none.
	Get(key string) (value string, ok bool, err error)
	// Set keeps value under key, replacing what was there.
	Set(key, value string) error
	// Remove forgets what is kept under key.
	Remove(key string) error
}

type memoryStorage struct {
	mu     sync.Mutex
	values map[string]string
}

// MemoryStorage keeps everything in memory only: what a client uses unless given its own, right for a server, whose
// devices are the requests it serves. Nothing outlives the process, so a new device id is made on each start unless
// the app gives its own.
func MemoryStorage() Storage {
	return &memoryStorage{values: map[string]string{}}
}

func (s *memoryStorage) Get(key string) (string, bool, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	value, ok := s.values[key]
	return value, ok, nil
}

func (s *memoryStorage) Set(key, value string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.values[key] = value
	return nil
}

func (s *memoryStorage) Remove(key string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	delete(s.values, key)
	return nil
}

type fileStorage struct {
	mu     sync.Mutex
	path   string
	values map[string]string
}

// FileStorage keeps everything in one JSON file at path, made when first written: a command-line tool or a desktop
// app, whose device id, values and unsent events then outlive each run. Each write replaces the file whole.
func FileStorage(path string) Storage {
	return &fileStorage{path: path}
}

// load reads the file once; a file missing or unreadable starts empty.
func (s *fileStorage) load() {
	if s.values != nil {
		return
	}
	s.values = map[string]string{}
	if data, err := os.ReadFile(s.path); err == nil {
		_ = json.Unmarshal(data, &s.values)
	}
}

func (s *fileStorage) Get(key string) (string, bool, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.load()
	value, ok := s.values[key]
	return value, ok, nil
}

func (s *fileStorage) Set(key, value string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.load()
	s.values[key] = value
	return s.write()
}

func (s *fileStorage) Remove(key string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.load()
	delete(s.values, key)
	return s.write()
}

// write replaces the file through a temporary one beside it, so a crash never leaves half of it.
func (s *fileStorage) write() error {
	data, err := json.Marshal(s.values)
	if err != nil {
		return err
	}
	if err := os.MkdirAll(filepath.Dir(s.path), 0o755); err != nil {
		return err
	}
	temporary, err := os.CreateTemp(filepath.Dir(s.path), ".viaveritas-*")
	if err != nil {
		return err
	}
	defer os.Remove(temporary.Name())
	if _, err := temporary.Write(data); err != nil {
		temporary.Close()
		return err
	}
	if err := temporary.Close(); err != nil {
		return err
	}
	return os.Rename(temporary.Name(), s.path)
}
