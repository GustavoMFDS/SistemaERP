package infrastructure

import (
	"context"
	"errors"
	"sync"
	"time"

	"github.com/example/sistemaemgo/internal/modules/auth/application"
)

type memorySession struct {
	state   application.SessionState
	expires time.Time
}

// MemorySessionStore is exclusively for explicitly configured single-process
// development/demo usage. It is not persistent and must not be a fallback.
type MemorySessionStore struct {
	mu    sync.Mutex
	items map[string]memorySession
	now   func() time.Time
}

var _ application.SessionStore = (*MemorySessionStore)(nil)

func NewMemorySessionStore() *MemorySessionStore {
	return &MemorySessionStore{items: make(map[string]memorySession), now: time.Now}
}

func (s *MemorySessionStore) lock(ctx context.Context) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	if s == nil {
		return errors.New("session backend unavailable")
	}
	s.mu.Lock()
	if err := ctx.Err(); err != nil {
		s.mu.Unlock()
		return err
	}
	if s.items == nil || s.now == nil {
		s.mu.Unlock()
		return errors.New("session backend uninitialized")
	}
	return nil
}

// Caller holds the mutex.
func (s *MemorySessionStore) current(id string) (memorySession, bool) {
	entry, ok := s.items[id]
	if ok && !entry.expires.After(s.now()) {
		delete(s.items, id)
		return memorySession{}, false
	}
	return entry, ok
}

func (s *MemorySessionStore) Create(ctx context.Context, state application.SessionState, ttl time.Duration) (bool, error) {
	if err := s.lock(ctx); err != nil {
		return false, err
	}
	defer s.mu.Unlock()
	if !state.Valid() || state.Generation != 1 || !application.ValidSessionTTL(ttl) {
		return false, application.ErrInvalidSessionState
	}
	if _, exists := s.current(state.FamilyID); exists {
		return false, nil
	}
	for id := range s.items {
		s.current(id)
	}
	if len(s.items) >= maxDevRefreshTokens {
		return false, errors.New("development session capacity exceeded")
	}
	s.items[state.FamilyID] = memorySession{state: state, expires: s.now().Add(ttl)}
	return true, nil
}

func (s *MemorySessionStore) Active(ctx context.Context, scope application.SessionScope) (bool, error) {
	if err := s.lock(ctx); err != nil {
		return false, err
	}
	defer s.mu.Unlock()
	if !scope.Valid() {
		return false, application.ErrInvalidSessionState
	}
	entry, ok := s.current(scope.FamilyID)
	return ok && entry.state.SessionScope == scope, nil
}

func (s *MemorySessionStore) Transition(ctx context.Context, old, next application.SessionState, ttl time.Duration) (bool, error) {
	if err := s.lock(ctx); err != nil {
		return false, err
	}
	defer s.mu.Unlock()
	if !application.ValidSessionTransition(old, next) || !application.ValidSessionTTL(ttl) {
		return false, application.ErrInvalidSessionState
	}
	entry, ok := s.current(old.FamilyID)
	if !ok || entry.state != old {
		return false, nil
	}
	s.items[old.FamilyID] = memorySession{state: next, expires: s.now().Add(ttl)}
	return true, nil
}

func (s *MemorySessionStore) Revoke(ctx context.Context, state application.SessionState) (bool, error) {
	if err := s.lock(ctx); err != nil {
		return false, err
	}
	defer s.mu.Unlock()
	if !state.Valid() {
		return false, application.ErrInvalidSessionState
	}
	entry, ok := s.current(state.FamilyID)
	if !ok || entry.state != state {
		return false, nil
	}
	delete(s.items, state.FamilyID)
	return true, nil
}
