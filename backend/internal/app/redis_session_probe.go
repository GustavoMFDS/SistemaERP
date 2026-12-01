package app

import (
	"context"
	"sync"
	"sync/atomic"
	"time"

	authapp "github.com/example/sistemaemgo/internal/modules/auth/application"
	authinfra "github.com/example/sistemaemgo/internal/modules/auth/infrastructure"
	"github.com/google/uuid"
	"github.com/redis/go-redis/v9"
)

// verifyRedisSessionFamilies validates the actual store used by authentication.
// Keep the previous security probe intact, with a separate bounded budget.
func verifyRedisSessionFamilies(parent context.Context, client *redis.Client) error {
	if client == nil {
		return securityProbeFailure("backend", nil, "missing")
	}
	return probeSessionFamilies(parent, authinfra.NewRedisSessionStore(client))
}

func probeSessionFamilies(parent context.Context, store authapp.SessionStore) error {
	if store == nil {
		return securityProbeFailure("backend", nil, "missing")
	}
	ctx, cancel := context.WithTimeout(parent, 6*time.Second)
	defer cancel()
	const ttl = 20 * time.Second
	a := authapp.SessionState{SessionScope: authapp.SessionScope{
		FamilyID: "esterium:startup:" + uuid.NewString(), UserID: uuid.NewString(), TenantID: uuid.NewString(), Generation: 1,
	}, RefreshID: uuid.NewString()}
	b := a
	b.TenantID, b.Generation, b.RefreshID = uuid.NewString(), 2, uuid.NewString()
	other := a
	other.FamilyID = "esterium:startup:" + uuid.NewString()
	other.RefreshID = uuid.NewString()
	// Only synthetic, uniquely named families are touched. TTL bounds residual
	// state if cleanup cannot run after a backend failure.
	defer func() {
		c, cancel := context.WithTimeout(context.Background(), time.Second)
		defer cancel()
		_, _ = store.Revoke(c, b)
		_, _ = store.Revoke(c, a)
		_, _ = store.Revoke(c, other)
	}()
	check := func(stage string, want bool, op func() (bool, error)) error {
		ok, err := op()
		if err != nil || ok != want {
			return securityProbeFailure(stage, err, "invariant")
		}
		return nil
	}
	if err := check("session-family-create", true, func() (bool, error) { return store.Create(ctx, a, ttl) }); err != nil {
		return err
	}
	if err := check("session-family-create", false, func() (bool, error) { return store.Create(ctx, a, ttl) }); err != nil {
		return err
	}
	if err := check("session-family-create", true, func() (bool, error) { return store.Create(ctx, other, ttl) }); err != nil {
		return err
	}
	if err := check("session-family-scope", true, func() (bool, error) { return store.Active(ctx, a.SessionScope) }); err != nil {
		return err
	}
	wrong := a.SessionScope
	wrong.UserID = uuid.NewString()
	if err := check("session-family-scope", false, func() (bool, error) { return store.Active(ctx, wrong) }); err != nil {
		return err
	}
	var wins atomic.Int32
	var failures securityProbeErrorCounts
	var wg sync.WaitGroup
	for range 4 {
		wg.Add(1)
		go func() {
			defer wg.Done()
			ok, err := store.Transition(ctx, a, b, ttl)
			if err != nil {
				failures.record(err)
			} else if ok {
				wins.Add(1)
			}
		}()
	}
	wg.Wait()
	if wins.Load() != 1 || failures.total.Load() != 0 {
		return failures.failure("session-family-transition")
	}
	if err := check("session-family-scope", false, func() (bool, error) { return store.Active(ctx, a.SessionScope) }); err != nil {
		return err
	}
	if err := check("session-family-scope", true, func() (bool, error) { return store.Active(ctx, b.SessionScope) }); err != nil {
		return err
	}
	if err := check("session-family-revoke", false, func() (bool, error) { return store.Revoke(ctx, a) }); err != nil {
		return err
	}
	if err := check("session-family-revoke", true, func() (bool, error) { return store.Revoke(ctx, b) }); err != nil {
		return err
	}
	if err := check("session-family-revoke", false, func() (bool, error) { return store.Active(ctx, b.SessionScope) }); err != nil {
		return err
	}
	if err := check("session-family-scope", true, func() (bool, error) { return store.Active(ctx, other.SessionScope) }); err != nil {
		return err
	}
	return check("session-family-revoke", true, func() (bool, error) { return store.Revoke(ctx, other) })
}
