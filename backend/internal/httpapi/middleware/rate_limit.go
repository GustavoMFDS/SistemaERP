package middleware

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"net"
	"net/http"
	"strings"
	"sync"
	"time"

	"github.com/example/sistemaemgo/internal/platform/redisdiag"
	"github.com/redis/go-redis/v9"
)

type RateLimitKeyFunc func(*http.Request) string

var (
	sharedFallbackLimiter   = newLocalRateLimiter()
	ErrRateLimitUnavailable = errors.New("rate limit backend unavailable")
)

func AllowRateLimit(ctx context.Context, rdb *redis.Client, name, key string, limit int, window time.Duration, failClosed bool) (bool, error) {
	if limit <= 0 || window <= 0 {
		return true, nil
	}
	if failClosed && rdb == nil {
		recordRateLimitFailure(name, ErrRateLimitUnavailable)
		return false, ErrRateLimitUnavailable
	}
	allowed, err := allowRequest(ctx, rdb, sharedFallbackLimiter, name, key, limit, window)
	if err != nil {
		if failClosed {
			recordRateLimitFailure(name, err)
			// Preserve only fixed context sentinels, never backend error text.
			if errors.Is(err, context.DeadlineExceeded) {
				return false, fmt.Errorf("%w: %w", ErrRateLimitUnavailable, context.DeadlineExceeded)
			}
			if errors.Is(err, context.Canceled) {
				return false, fmt.Errorf("%w: %w", ErrRateLimitUnavailable, context.Canceled)
			}
			return false, ErrRateLimitUnavailable
		}
		return sharedFallbackLimiter.allow(name+":"+key, limit, window), nil
	}
	return allowed, nil
}

func RateLimit(rdb *redis.Client, name string, limit int, window time.Duration, failClosed bool, keyFn RateLimitKeyFunc) func(http.Handler) http.Handler {
	if limit <= 0 || window <= 0 {
		return func(next http.Handler) http.Handler { return next }
	}
	local := newLocalRateLimiter()

	return func(next http.Handler) http.Handler {
		return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			keyPart := strings.TrimSpace(keyFn(r))
			if keyPart == "" {
				keyPart = "anonymous"
			}
			if failClosed && rdb == nil {
				recordRateLimitFailure(name, ErrRateLimitUnavailable)
				writeMiddlewareError(w, r, http.StatusServiceUnavailable, "service_unavailable", "rate limit backend unavailable")
				return
			}
			allowed, err := allowRequest(r.Context(), rdb, local, name, keyPart, limit, window)
			if err != nil {
				if failClosed {
					recordRateLimitFailure(name, err)
					writeMiddlewareError(w, r, http.StatusServiceUnavailable, "service_unavailable", "rate limit backend unavailable")
					return
				}
				allowed = local.allow(name+":"+keyPart, limit, window)
			}
			if !allowed {
				w.Header().Set("Retry-After", fmt.Sprintf("%.0f", window.Seconds()))
				writeMiddlewareError(w, r, http.StatusTooManyRequests, "rate_limit", "rate limit exceeded")
				return
			}
			next.ServeHTTP(w, r)
		})
	}
}

func HashRateLimitIdentifier(identifier string) string {
	normalized := strings.ToLower(strings.TrimSpace(identifier))
	if normalized == "" {
		normalized = "blank"
	}
	sum := sha256.Sum256([]byte(normalized))
	return hex.EncodeToString(sum[:])
}

func RateLimitByIP(r *http.Request) string {
	host, _, err := net.SplitHostPort(r.RemoteAddr)
	if err == nil {
		return host
	}
	return r.RemoteAddr
}

func RateLimitByTenantUserOrIP(r *http.Request) string {
	if au, ok := GetAuthUser(r.Context()); ok {
		return au.TenantID + ":" + au.UserID
	}
	return RateLimitByIP(r)
}

func allowRequest(ctx context.Context, rdb *redis.Client, local *localRateLimiter, name, key string, limit int, window time.Duration) (bool, error) {
	if rdb == nil {
		if local == nil {
			return false, ErrRateLimitUnavailable
		}
		return local.allow(name+":"+key, limit, window), nil
	}

	const script = `local count = redis.call('INCR', KEYS[1])
local ttl = redis.call('PTTL', KEYS[1])
if count == 1 or ttl < 0 then
  redis.call('PEXPIRE', KEYS[1], ARGV[1])
end
return count`
	redisKey := "rl:" + name + ":" + key
	redisCtx, cancel := context.WithTimeout(ctx, 200*time.Millisecond)
	defer cancel()

	stats := rdb.PoolStats()
	busy := stats.TotalConns > 0 && stats.IdleConns == 0
	started := time.Now()
	count, err := rdb.Eval(redisCtx, script, []string{redisKey}, window.Milliseconds()).Int64()
	recordRateLimitDuration(name, err, time.Since(started), busy)
	if err != nil {
		recordRateLimitPoolObservation(name, err, redisdiag.ObservePool(stats, rdb.PoolStats()))
	}
	if err != nil {
		return false, err
	}
	return count <= int64(limit), nil
}

type localRateLimiter struct {
	mu      sync.Mutex
	buckets map[string]localRateBucket
}

type localRateBucket struct {
	count   int
	expires time.Time
}

func newLocalRateLimiter() *localRateLimiter {
	return &localRateLimiter{buckets: make(map[string]localRateBucket)}
}

func (l *localRateLimiter) allow(key string, limit int, window time.Duration) bool {
	now := time.Now()
	l.mu.Lock()
	defer l.mu.Unlock()

	bucket := l.buckets[key]
	if bucket.expires.IsZero() || now.After(bucket.expires) {
		l.buckets[key] = localRateBucket{count: 1, expires: now.Add(window)}
		return true
	}
	bucket.count++
	l.buckets[key] = bucket
	return bucket.count <= limit
}
