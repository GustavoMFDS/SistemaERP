//go:build integration

package integration

import (
	"context"
	"os"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	authapp "github.com/example/sistemaemgo/internal/modules/auth/application"
	authinfra "github.com/example/sistemaemgo/internal/modules/auth/infrastructure"
	"github.com/google/uuid"
	"github.com/redis/go-redis/v9"
)

func TestRedisSessionFamilyAtomicTransition(t *testing.T) {
	addr := os.Getenv("TEST_REDIS_ADDR")
	if addr == "" {
		t.Skip("TEST_REDIS_ADDR not configured")
	}
	client := redis.NewClient(&redis.Options{Addr: addr, MaxRetries: -1})
	t.Cleanup(func() { _ = client.Close() })
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	store := authinfra.NewRedisSessionStore(client)
	first := authapp.SessionState{SessionScope: authapp.SessionScope{
		FamilyID: uuid.NewString(), UserID: "test-user", TenantID: "tenant-a", Generation: 1,
	}, RefreshID: uuid.NewString()}
	other := first
	other.FamilyID = uuid.NewString()
	t.Cleanup(func() {
		cleanup, stop := context.WithTimeout(context.Background(), 2*time.Second)
		defer stop()
		_ = client.Del(cleanup, "auth:session:v1:"+first.FamilyID, "auth:session:v1:"+other.FamilyID).Err()
	})
	check := func(want bool, op func() (bool, error)) {
		t.Helper()
		got, err := op()
		if got != want || err != nil {
			t.Fatalf("session operation got=%v want=%v err=%v", got, want, err)
		}
	}
	ttl := time.Minute
	check(true, func() (bool, error) { return store.Create(ctx, first, ttl) })
	check(false, func() (bool, error) { return store.Create(ctx, first, ttl) })
	check(true, func() (bool, error) { return store.Create(ctx, other, ttl) })
	refreshed := first
	refreshed.RefreshID = uuid.NewString()
	check(true, func() (bool, error) { return store.Transition(ctx, first, refreshed, ttl) })
	check(true, func() (bool, error) { return store.Active(ctx, first.SessionScope) })
	check(false, func() (bool, error) { return store.Revoke(ctx, first) })
	var wg sync.WaitGroup
	var wins, failures atomic.Int32
	winner := make(chan authapp.SessionState, 16)
	for range 16 {
		wg.Add(1)
		go func() {
			defer wg.Done()
			next := refreshed
			next.TenantID = "tenant-b"
			next.Generation = 2
			next.RefreshID = uuid.NewString()
			ok, err := store.Transition(ctx, refreshed, next, ttl)
			if err != nil {
				failures.Add(1)
			} else if ok {
				wins.Add(1)
				winner <- next
			}
		}()
	}
	wg.Wait()
	if wins.Load() != 1 || failures.Load() != 0 {
		t.Fatalf("wins=%d errors=%d", wins.Load(), failures.Load())
	}
	next := <-winner
	check(false, func() (bool, error) { return store.Active(ctx, first.SessionScope) })
	check(false, func() (bool, error) { return store.Revoke(ctx, refreshed) })
	check(true, func() (bool, error) { return store.Active(ctx, next.SessionScope) })
	check(true, func() (bool, error) { return store.Active(ctx, other.SessionScope) })
	remaining, err := client.TTL(ctx, "auth:session:v1:"+first.FamilyID).Result()
	if err != nil || remaining <= 0 || remaining > ttl {
		t.Fatalf("invalid rotation TTL=%v err=%v", remaining, err)
	}
	check(true, func() (bool, error) { return store.Revoke(ctx, next) })
	check(false, func() (bool, error) { return store.Active(ctx, next.SessionScope) })
	check(true, func() (bool, error) { return store.Active(ctx, other.SessionScope) })
	check(true, func() (bool, error) { return store.Revoke(ctx, other) })
}
