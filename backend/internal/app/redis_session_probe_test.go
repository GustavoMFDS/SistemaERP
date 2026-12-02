package app

import (
	"context"
	"errors"
	"testing"
	"time"

	authapp "github.com/example/sistemaemgo/internal/modules/auth/application"
	authinfra "github.com/example/sistemaemgo/internal/modules/auth/infrastructure"
)

type faultSessionProbeStore struct {
	authapp.SessionStore
	mode string
}

func (s faultSessionProbeStore) Create(ctx context.Context, state authapp.SessionState, ttl time.Duration) (bool, error) {
	if s.mode == "create-error" {
		return false, diagnosticSyntheticSecret
	}
	return s.SessionStore.Create(ctx, state, ttl)
}
func (s faultSessionProbeStore) Active(ctx context.Context, scope authapp.SessionScope) (bool, error) {
	if s.mode == "scope-open" {
		return true, nil
	}
	return s.SessionStore.Active(ctx, scope)
}
func (s faultSessionProbeStore) Transition(ctx context.Context, old, next authapp.SessionState, ttl time.Duration) (bool, error) {
	if s.mode == "multiple-winners" {
		return true, nil
	}
	if s.mode == "deadline" {
		return false, context.DeadlineExceeded
	}
	return s.SessionStore.Transition(ctx, old, next, ttl)
}
func (s faultSessionProbeStore) Revoke(ctx context.Context, state authapp.SessionState) (bool, error) {
	if s.mode == "revoke-open" {
		return true, nil
	}
	return s.SessionStore.Revoke(ctx, state)
}

func TestSessionFamilyStartupProbe(t *testing.T) {
	for _, tc := range []struct{ mode, stage, reason string }{
		{"normal", "", ""},
		{"create-error", "session-family-create", "backend-error"},
		{"scope-open", "session-family-scope", "invariant"},
		{"multiple-winners", "session-family-transition", "invariant"},
		{"deadline", "session-family-transition", "deadline"},
		{"revoke-open", "session-family-revoke", "invariant"},
	} {
		t.Run(tc.mode, func(t *testing.T) {
			store := faultSessionProbeStore{SessionStore: authinfra.NewMemorySessionStore(), mode: tc.mode}
			err := probeSessionFamilies(context.Background(), store)
			stage, reason := RedisSecurityDiagnostic(err)
			if stage != tc.stage || reason != tc.reason || (err == nil) != (tc.stage == "") {
				t.Fatalf("unexpected diagnostic %q/%q err=%v", stage, reason, err)
			}
			if tc.mode == "create-error" && (!errors.Is(err, diagnosticSyntheticSecret) || err.Error() == diagnosticSyntheticSecret.Error()) {
				t.Fatal("cause was lost or exposed")
			}
		})
	}
	if stage, reason := RedisSecurityDiagnostic(verifyRedisSessionFamilies(context.Background(), nil)); stage != "backend" || reason != "missing" {
		t.Fatal("nil backend accepted")
	}
}
