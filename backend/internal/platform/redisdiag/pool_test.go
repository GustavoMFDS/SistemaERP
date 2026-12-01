package redisdiag

import (
	"reflect"
	"testing"
	"time"

	"github.com/redis/go-redis/v9"
)

func TestObservePool(t *testing.T) {
	a := &redis.PoolStats{WaitCount: 10, Timeouts: 3, Misses: 5, Unusable: 2, StaleConns: 7, WaitDurationNs: int64(time.Second)}
	b := &redis.PoolStats{WaitCount: 12, Timeouts: 4, Misses: 6, Unusable: 2, StaleConns: 8, WaitDurationNs: int64(time.Second + 125*time.Millisecond)}
	got := ObservePool(a, b)
	if got != (PoolObservation{Waits: 2, Timeouts: 1, Misses: 1, Stale: 1, WaitMillis: 125}) {
		t.Fatalf("unexpected delta: %+v", got)
	}
	if !reflect.DeepEqual(got.Signals(), []string{"completed_wait", "pool_timeout", "miss", "stale"}) {
		t.Fatal("unexpected signals")
	}
	if !reflect.DeepEqual(ObservePool(b, a).Signals(), []string{"none"}) {
		t.Fatal("counter reset misinterpreted")
	}
	if !reflect.DeepEqual(ObservePool(nil, b).Signals(), []string{"none"}) {
		t.Fatal("missing snapshot misinterpreted")
	}
}
