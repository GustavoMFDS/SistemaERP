package infrastructure

import (
	"context"
	"errors"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/example/sistemaemgo/internal/modules/auth/application"
)

func sessionFixture(id string) application.SessionState {
	return application.SessionState{SessionScope: application.SessionScope{
		FamilyID: id, UserID: "user", TenantID: "company-a", Generation: 1,
	}, RefreshID: "jti-a"}
}

func requireSessionResult(t *testing.T, want bool, op func() (bool, error)) {
	t.Helper()
	got, err := op()
	if err != nil || got != want {
		t.Fatalf("got %v, %v; want %v", got, err, want)
	}
}

func TestMemorySessionLifecycle(t *testing.T) {
	ctx := context.Background()
	store := NewMemorySessionStore()
	a, b := sessionFixture("family-a"), sessionFixture("family-b")
	ttl := time.Minute
	requireSessionResult(t, true, func() (bool, error) { return store.Create(ctx, a, ttl) })
	requireSessionResult(t, true, func() (bool, error) { return store.Create(ctx, b, ttl) })
	requireSessionResult(t, false, func() (bool, error) { return store.Create(ctx, a, ttl) })
	refresh := a
	refresh.RefreshID = "jti-b"
	requireSessionResult(t, true, func() (bool, error) { return store.Transition(ctx, a, refresh, ttl) })
	requireSessionResult(t, true, func() (bool, error) { return store.Active(ctx, a.SessionScope) })
	requireSessionResult(t, false, func() (bool, error) { return store.Revoke(ctx, a) })
	next := refresh
	next.TenantID, next.Generation, next.RefreshID = "company-b", 2, "jti-c"
	requireSessionResult(t, true, func() (bool, error) { return store.Transition(ctx, refresh, next, ttl) })
	requireSessionResult(t, false, func() (bool, error) { return store.Active(ctx, a.SessionScope) })
	requireSessionResult(t, false, func() (bool, error) { return store.Transition(ctx, refresh, next, ttl) })
	requireSessionResult(t, false, func() (bool, error) { return store.Revoke(ctx, refresh) })
	requireSessionResult(t, true, func() (bool, error) { return store.Active(ctx, b.SessionScope) })
	requireSessionResult(t, true, func() (bool, error) { return store.Active(ctx, next.SessionScope) })
	requireSessionResult(t, true, func() (bool, error) { return store.Revoke(ctx, next) })
	requireSessionResult(t, false, func() (bool, error) { return store.Active(ctx, next.SessionScope) })
	requireSessionResult(t, true, func() (bool, error) { return store.Active(ctx, b.SessionScope) })
}

func TestMemorySessionConcurrentTransitions(t *testing.T) {
	ctx := context.Background()
	store := NewMemorySessionStore()
	a := sessionFixture("race")
	requireSessionResult(t, true, func() (bool, error) { return store.Create(ctx, a, time.Minute) })
	var wins, failures atomic.Int32
	var wg sync.WaitGroup
	for i := 0; i < 32; i++ {
		wg.Add(1)
		go func(i int) {
			defer wg.Done()
			next := a
			next.RefreshID = "next-" + time.Duration(i).String()
			if i%2 == 0 {
				next.TenantID, next.Generation = "company-b", 2
			}
			ok, err := store.Transition(ctx, a, next, time.Minute)
			if err != nil {
				failures.Add(1)
			} else if ok {
				wins.Add(1)
			}
		}(i)
	}
	wg.Wait()
	if wins.Load() != 1 || failures.Load() != 0 {
		t.Fatalf("wins=%d errors=%d", wins.Load(), failures.Load())
	}
	requireSessionResult(t, false, func() (bool, error) { return store.Revoke(ctx, a) })
}

func TestMemorySessionExpiryAndInvalidInputs(t *testing.T) {
	ctx := context.Background()
	store := NewMemorySessionStore()
	now := time.Now()
	store.now = func() time.Time { return now }
	a := sessionFixture("expiry")
	requireSessionResult(t, true, func() (bool, error) { return store.Create(ctx, a, 2*time.Second) })
	now = now.Add(time.Second)
	next := a
	next.RefreshID = "new"
	requireSessionResult(t, true, func() (bool, error) { return store.Transition(ctx, a, next, 2*time.Second) })
	now = now.Add(time.Second)
	requireSessionResult(t, true, func() (bool, error) { return store.Active(ctx, a.SessionScope) })
	now = now.Add(time.Second)
	requireSessionResult(t, false, func() (bool, error) { return store.Active(ctx, a.SessionScope) })
	requireSessionResult(t, false, func() (bool, error) { return store.Transition(ctx, next, a, time.Minute) })
	b := sessionFixture("invalid")
	if ok, err := store.Create(ctx, b, time.Millisecond); ok || !errors.Is(err, application.ErrInvalidSessionState) {
		t.Fatal("invalid TTL accepted")
	}
	b.Generation = 2
	if ok, err := store.Create(ctx, b, time.Minute); ok || !errors.Is(err, application.ErrInvalidSessionState) {
		t.Fatal("invalid initial generation accepted")
	}
	canceled, cancel := context.WithCancel(ctx)
	cancel()
	if ok, err := store.Create(canceled, a, time.Minute); ok || !errors.Is(err, context.Canceled) {
		t.Fatal("canceled create accepted")
	}
	if ok, err := NewRedisSessionStore(nil).Active(ctx, a.SessionScope); ok || err == nil {
		t.Fatal("missing Redis accepted")
	}
}

func TestSessionTransitionValidation(t *testing.T) {
	a := sessionFixture("validation")
	for _, tc := range []struct {
		name   string
		mutate func(*application.SessionState)
	}{
		{"cross-family", func(s *application.SessionState) { s.FamilyID = "other" }},
		{"cross-user", func(s *application.SessionState) { s.UserID = "other" }},
		{"same-refresh", func(s *application.SessionState) { s.RefreshID = a.RefreshID }},
		{"no-generation-change", func(s *application.SessionState) { s.TenantID = "company-b" }},
		{"skip-generation", func(s *application.SessionState) { s.TenantID = "company-b"; s.Generation = 3 }},
		{"same-tenant-bump", func(s *application.SessionState) { s.Generation = 2 }},
		{"empty-destination", func(s *application.SessionState) { s.TenantID = "" }},
	} {
		t.Run(tc.name, func(t *testing.T) {
			next := a
			next.RefreshID = "new"
			tc.mutate(&next)
			if application.ValidSessionTransition(a, next) {
				t.Fatal("invalid transition accepted")
			}
		})
	}
}

// Returning to the original tenant must not resurrect its first generation.
func TestMemorySessionReturnToTenantFencesOriginalGeneration(t *testing.T) {
	ctx := context.Background()
	store := NewMemorySessionStore()
	a := sessionFixture("return")
	b := a
	b.TenantID, b.Generation, b.RefreshID = "company-b", 2, "jti-b"
	c := b
	c.TenantID, c.Generation, c.RefreshID = "company-a", 3, "jti-c"
	requireSessionResult(t, true, func() (bool, error) { return store.Create(ctx, a, time.Minute) })
	requireSessionResult(t, true, func() (bool, error) { return store.Transition(ctx, a, b, time.Minute) })
	requireSessionResult(t, true, func() (bool, error) { return store.Transition(ctx, b, c, time.Minute) })
	requireSessionResult(t, false, func() (bool, error) { return store.Active(ctx, a.SessionScope) })
	requireSessionResult(t, false, func() (bool, error) { return store.Active(ctx, b.SessionScope) })
	requireSessionResult(t, true, func() (bool, error) { return store.Active(ctx, c.SessionScope) })
}

func TestMemorySessionSwitchVersusRevoke(t *testing.T) {
	ctx := context.Background()
	for range 32 {
		store := NewMemorySessionStore()
		a := sessionFixture("race")
		b := a
		b.TenantID, b.Generation, b.RefreshID = "company-b", 2, "jti-b"
		requireSessionResult(t, true, func() (bool, error) { return store.Create(ctx, a, time.Minute) })
		var wins, failures atomic.Int32
		var wg sync.WaitGroup
		for _, op := range []func() (bool, error){
			func() (bool, error) { return store.Transition(ctx, a, b, time.Minute) },
			func() (bool, error) { return store.Revoke(ctx, a) },
		} {
			wg.Add(1)
			go func() {
				defer wg.Done()
				ok, err := op()
				if err != nil {
					failures.Add(1)
				} else if ok {
					wins.Add(1)
				}
			}()
		}
		wg.Wait()
		if wins.Load() != 1 || failures.Load() != 0 {
			t.Fatalf("wins=%d errors=%d", wins.Load(), failures.Load())
		}
		requireSessionResult(t, false, func() (bool, error) { return store.Active(ctx, a.SessionScope) })
	}
}
