package app

import (
	"context"
	"errors"
	"fmt"
	"net/url"
	"os"
	"regexp"
	"runtime"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/example/sistemaemgo/internal/config"
	"github.com/example/sistemaemgo/internal/httpapi/middleware"
	authapp "github.com/example/sistemaemgo/internal/modules/auth/application"
	authinfra "github.com/example/sistemaemgo/internal/modules/auth/infrastructure"
	"github.com/redis/go-redis/v9"
)

// TestGarnetNativeSecurityRecovery is driven twice by the disposable Windows
// AOF smoke, with a hard process stop between phases. It uses the production
// TLS configuration, token store and rate limiter rather than raw Redis alone.
func TestGarnetNativeSecurityRecovery(t *testing.T) {
	phase := os.Getenv("ESTERIUM_TEST_GARNET_RECOVERY_STAGE")
	id := os.Getenv("ESTERIUM_TEST_GARNET_RECOVERY_ID")
	password := os.Getenv("ESTERIUM_TEST_GARNET_RECOVERY_PASSWORD")
	cert := os.Getenv("ESTERIUM_TEST_GARNET_RECOVERY_CERT")
	if phase == "" && id == "" && password == "" && cert == "" {
		t.Skip("requires isolated native Garnet Windows CI")
	}
	if runtime.GOOS != "windows" || os.Getenv("GITHUB_ACTIONS") != "true" ||
		os.Getenv("RUNNER_ENVIRONMENT") != "github-hosted" ||
		(phase != "write" && phase != "verify") ||
		!regexp.MustCompile("^[0-9a-f]{32}$").MatchString(id) ||
		password != "ci-only-garnet-"+id || cert == "" {
		t.Fatal("native Garnet contract requires explicit disposable Windows CI fixture")
	}
	u := url.URL{Scheme: "rediss", Host: "localhost:64325", User: url.UserPassword("esteriumcache", password)}
	options, err := redis.ParseURL(u.String())
	if err != nil {
		t.Fatal("invalid synthetic TLS URL")
	}
	options.MaxRetries = -1
	if err := configureRedisTLS(config.Config{RedisURL: u.String(), RedisCACertFile: cert}, options); err != nil {
		t.Fatal("native Garnet TLS configuration failed")
	}
	options.ContextTimeoutEnabled = true
	configureLocalRedisStartupDialer(options)
	configureLocalGarnetTransport(options)
	if options.PoolSize != 1 || options.MaxActiveConns != 1 {
		t.Fatal("native recovery did not use the local transport policy")
	}
	client := redis.NewClient(options)
	defer client.Close()
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	if err := client.Ping(ctx).Err(); err != nil {
		t.Fatal("native Garnet authenticated TLS connection failed")
	}

	store := authinfra.NewRefreshTokenStore(client)
	user := "ci-user-" + id
	active, used, revoked := id+":active", id+":used", id+":revoked"
	expiring := id + ":expiring"
	const limit = 3
	const window = 5 * time.Minute
	throttle := func(want bool) {
		t.Helper()
		allowed, err := middleware.AllowRateLimit(ctx, client, "garnet_recovery_contract", id, limit, window, true)
		if err != nil || allowed != want {
			t.Fatalf("rate limit contract failed: allowed=%v want=%v", allowed, want)
		}
	}
	consume := func(token, owner string, want bool) {
		t.Helper()
		ok, err := store.Consume(ctx, token, owner)
		if err != nil || ok != want {
			t.Fatalf("refresh token contract failed: consumed=%v want=%v", ok, want)
		}
	}

	if phase == "write" {
		if err := verifyRedisSecurityPrimitives(ctx, client); err != nil {
			stage, reason := RedisSecurityDiagnostic(err)
			t.Fatalf("production startup security probe failed: stage=%q reason=%q pool_observation=%q",
				stage, reason, RedisSecurityPoolDiagnostic(err))
		}
		// Keep the historical 16-worker integration contract separate from
		// the bounded four-call production startup probe.
		const workers = 16
		const concurrentLimit = 5
		parallelToken := id + ":parallel"
		if err := store.Save(ctx, parallelToken, user, 60); err != nil {
			t.Fatal("concurrent refresh fixture save failed")
		}
		var consumed, allowed, failures atomic.Int32
		var wg sync.WaitGroup
		for range workers {
			wg.Add(1)
			go func() {
				defer wg.Done()
				ok, err := store.Consume(ctx, parallelToken, user)
				if err != nil {
					failures.Add(1)
				} else if ok {
					consumed.Add(1)
				}
			}()
		}
		wg.Wait()
		if failures.Load() != 0 || consumed.Load() != 1 {
			t.Fatalf("16-worker refresh contract: consumed=%d failures=%d", consumed.Load(), failures.Load())
		}
		consume(parallelToken, user, false)
		for range workers {
			wg.Add(1)
			go func() {
				defer wg.Done()
				ok, err := middleware.AllowRateLimit(ctx, client, "garnet_parallel_contract", id, concurrentLimit, time.Minute, true)
				if err != nil {
					failures.Add(1)
				} else if ok {
					allowed.Add(1)
				}
			}()
		}
		wg.Wait()
		if failures.Load() != 0 || allowed.Load() != concurrentLimit {
			t.Fatalf("16-worker limiter contract: allowed=%d failures=%d", allowed.Load(), failures.Load())
		}
		counter, err := client.Get(ctx, "rl:garnet_parallel_contract:"+id).Int64()
		if err != nil || counter != workers {
			t.Fatalf("native limiter counter mismatch: count=%d", counter)
		}
		// Repeat with independent keys so a single successful burst does not
		// hide a stall during later concurrent operations.
		for round := 1; round <= 3; round++ {
			key := fmt.Sprintf("%s:round:%d", id, round)
			var permitted, failed atomic.Int32
			started := time.Now()
			for range workers {
				wg.Add(1)
				go func() {
					defer wg.Done()
					ok, err := middleware.AllowRateLimit(ctx, client, "garnet_parallel_contract", key, concurrentLimit, time.Minute, true)
					if err != nil {
						failed.Add(1)
					} else if ok {
						permitted.Add(1)
					}
				}()
			}
			wg.Wait()
			count, err := client.Get(ctx, "rl:garnet_parallel_contract:"+key).Int64()
			if failed.Load() != 0 || permitted.Load() != concurrentLimit || err != nil || count != workers {
				t.Fatalf("native repeated limiter round=%d allowed=%d errors=%d count=%d", round, permitted.Load(), failed.Load(), count)
			}
			t.Logf("PASS: native limiter round=%d elapsed-ms=%d count=%d", round, time.Since(started).Milliseconds(), count)
		}
		t.Log("PASS: 16-worker native Garnet refresh and limiter contract")
		for _, token := range []string{active, used, revoked} {
			if err := store.Save(ctx, token, user, 300); err != nil {
				t.Fatal("refresh token persistence failed")
			}
		}
		consume(active, "other-user", false)
		consume(used, user, true)
		if err := store.Revoke(ctx, revoked); err != nil {
			t.Fatal("refresh revocation failed")
		}
		if err := store.Save(ctx, expiring, user, 1); err != nil {
			t.Fatal("short-lived refresh token persistence failed")
		}
		time.Sleep(1500 * time.Millisecond)
		consume(expiring, user, false)
		for range limit {
			throttle(true)
		}
		throttle(false)
		verifySessionFamilyRecovery(t, client, phase, id)
		if err := verifyRedisSessionFamilies(context.Background(), client); err != nil {
			stage, reason := RedisSecurityDiagnostic(err)
			t.Fatalf("native session family startup contract failed: stage=%q reason=%q", stage, reason)
		}
		return
	}

	consume(used, user, false)
	consume(revoked, user, false)
	consume(expiring, user, false)
	consume(active, user, true)
	consume(active, user, false)
	throttle(false)
	if allowed, err := middleware.AllowRateLimit(ctx, nil, "garnet_recovery_contract", id, limit, window, true); allowed || !errors.Is(err, middleware.ErrRateLimitUnavailable) {
		t.Fatal("security limiter accepted a missing backend")
	}
	verifySessionFamilyRecovery(t, client, phase, id)
}

// verifySessionFamilyRecovery uses the same isolated TLS/AOF fixture as the
// refresh-token contract. After hard restart, the old generation must stay
// fenced and the replacement must remain revocable.
func verifySessionFamilyRecovery(t *testing.T, client *redis.Client, phase, id string) {
	t.Helper()
	// Preserve the historical probe order and budget. The added family
	// contract has its own bounded context and cannot prewarm that probe.
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	store := authinfra.NewRedisSessionStore(client)
	first := authapp.SessionState{SessionScope: authapp.SessionScope{
		FamilyID: id + ":family", UserID: "ci-user-" + id, TenantID: "tenant-a", Generation: 1,
	}, RefreshID: id + ":initial"}
	next := first
	next.TenantID, next.Generation, next.RefreshID = "tenant-b", 2, id+":next"
	other := first
	other.FamilyID = id + ":independent"
	revoked := first
	revoked.FamilyID = id + ":revoked-family"
	check := func(want bool, op func() (bool, error)) {
		t.Helper()
		got, err := op()
		if err != nil || got != want {
			t.Fatalf("native session family contract: got=%v want=%v backend-error=%v", got, want, err != nil)
		}
	}
	if phase == "write" {
		check(true, func() (bool, error) { return store.Create(ctx, first, 300*time.Second) })
		check(false, func() (bool, error) { return store.Create(ctx, first, 300*time.Second) })
		check(true, func() (bool, error) { return store.Create(ctx, other, 300*time.Second) })
		check(true, func() (bool, error) { return store.Create(ctx, revoked, 300*time.Second) })
		check(true, func() (bool, error) { return store.Revoke(ctx, revoked) })
		check(true, func() (bool, error) { return store.Transition(ctx, first, next, 300*time.Second) })
	}
	check(false, func() (bool, error) { return store.Active(ctx, revoked.SessionScope) })
	check(false, func() (bool, error) { return store.Revoke(ctx, revoked) })
	check(false, func() (bool, error) { return store.Active(ctx, first.SessionScope) })
	check(false, func() (bool, error) { return store.Transition(ctx, first, next, 300*time.Second) })
	check(false, func() (bool, error) { return store.Revoke(ctx, first) })
	check(true, func() (bool, error) { return store.Active(ctx, next.SessionScope) })
	check(true, func() (bool, error) { return store.Active(ctx, other.SessionScope) })
	if phase == "verify" {
		check(true, func() (bool, error) { return store.Revoke(ctx, next) })
		check(false, func() (bool, error) { return store.Active(ctx, next.SessionScope) })
		check(true, func() (bool, error) { return store.Active(ctx, other.SessionScope) })
		check(true, func() (bool, error) { return store.Revoke(ctx, other) })
	}
	t.Log("PASS: native Garnet session family generation contract: " + phase)
}
