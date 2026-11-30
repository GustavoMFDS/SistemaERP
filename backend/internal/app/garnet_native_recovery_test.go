package app

import (
	"context"
	"errors"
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
	authinfra "github.com/example/sistemaemgo/internal/modules/auth/infrastructure"
	"github.com/redis/go-redis/v9"
)

type nativeLimiterDiagnostic struct {
	enabled atomic.Bool
	mu      sync.Mutex
	counts  map[string]int
}

func (h *nativeLimiterDiagnostic) DialHook(next redis.DialHook) redis.DialHook {
	return next
}

func (h *nativeLimiterDiagnostic) ProcessPipelineHook(next redis.ProcessPipelineHook) redis.ProcessPipelineHook {
	return next
}

func (h *nativeLimiterDiagnostic) ProcessHook(next redis.ProcessHook) redis.ProcessHook {
	return func(ctx context.Context, cmd redis.Cmder) error {
		err := next(ctx, cmd)
		if h.enabled.Load() && cmd.Name() == "eval" {
			label := "success"
			if err != nil {
				label = redisStartupPingFailureKind(err)
				switch label {
				case "deadline", "canceled", "certificate-validation", "redis-response", "tls-protocol", "transport-transient":
				default:
					label = "other"
				}
			}
			h.mu.Lock()
			h.counts[label]++
			h.mu.Unlock()
		}
		return err
	}
}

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
	// Mirror the local production request deadline and TLS dialer policy.
	options.ContextTimeoutEnabled = true
	// Diagnostic only: constrain transport to one connection, not callers.
	options.PoolSize = 1
	options.MaxActiveConns = 1
	t.Log("DIAGNOSTIC: original batch order, one active connection")
	configureLocalRedisStartupDialer(options)
	client := redis.NewClient(options)
	diagnostic := &nativeLimiterDiagnostic{counts: make(map[string]int)}
	client.AddHook(diagnostic)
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
			t.Fatal("production startup security probe failed")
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
		var deadline, canceled, other atomic.Int32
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
		diagnostic.enabled.Store(true)
		started := time.Now()
		for range workers {
			wg.Add(1)
			go func() {
				defer wg.Done()
				ok, err := middleware.AllowRateLimit(ctx, client, "garnet_parallel_contract", id, concurrentLimit, time.Minute, true)
				if err != nil {
					failures.Add(1)
					switch {
					case errors.Is(err, context.DeadlineExceeded):
						deadline.Add(1)
					case errors.Is(err, context.Canceled):
						canceled.Add(1)
					default:
						other.Add(1)
					}
				} else if ok {
					allowed.Add(1)
				}
			}()
		}
		wg.Wait()
		diagnostic.enabled.Store(false)
		t.Logf("native limiter diagnostic: elapsed-ms=%d success=%d deadline=%d canceled=%d certificate=%d redis-response=%d tls=%d transport=%d other=%d", time.Since(started).Milliseconds(), diagnostic.counts["success"], diagnostic.counts["deadline"], diagnostic.counts["canceled"], diagnostic.counts["certificate-validation"], diagnostic.counts["redis-response"], diagnostic.counts["tls-protocol"], diagnostic.counts["transport-transient"], diagnostic.counts["other"])
		if failures.Load() != 0 || allowed.Load() != concurrentLimit {
			// Diagnostic only: an ambiguous timeout is never retried on
			// the original key. Observe the synthetic counter after a
			// bounded settle, then use an independent fresh key.
			time.Sleep(time.Second)
			readCtx, readCancel := context.WithTimeout(context.Background(), 2*time.Second)
			counter, readErr := client.Get(readCtx, "rl:garnet_parallel_contract:"+id).Int64()
			readCancel()
			switch {
			case readErr == nil:
				t.Logf("post-timeout diagnostic: first counter=%d", counter)
			case errors.Is(readErr, redis.Nil):
				t.Log("post-timeout diagnostic: first counter absent")
			default:
				t.Logf("post-timeout diagnostic: counter read=%s", redisStartupPingFailureKind(readErr))
			}
			stats := client.PoolStats()
			t.Logf("post-timeout diagnostic: connections=%d idle=%d stale=%d", stats.TotalConns, stats.IdleConns, stats.StaleConns)
			var secondAllowed, secondErrors atomic.Int32
			diagnostic.mu.Lock()
			clear(diagnostic.counts)
			diagnostic.mu.Unlock()
			diagnostic.enabled.Store(true)
			secondStarted := time.Now()
			for range workers {
				wg.Add(1)
				go func() {
					defer wg.Done()
					ok, err := middleware.AllowRateLimit(ctx, client, "garnet_parallel_contract_second", id, concurrentLimit, time.Minute, true)
					if err != nil {
						secondErrors.Add(1)
					} else if ok {
						secondAllowed.Add(1)
					}
				}()
			}
			wg.Wait()
			diagnostic.enabled.Store(false)
			t.Logf("second independent batch: elapsed-ms=%d allowed=%d errors=%d transport=%d success=%d", time.Since(secondStarted).Milliseconds(), secondAllowed.Load(), secondErrors.Load(), diagnostic.counts["transport-transient"], diagnostic.counts["success"])
			t.Fatalf("16-worker limiter contract: allowed=%d failures=%d deadline=%d canceled=%d other=%d", allowed.Load(), failures.Load(), deadline.Load(), canceled.Load(), other.Load())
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
}
