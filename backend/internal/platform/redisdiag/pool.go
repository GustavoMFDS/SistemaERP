package redisdiag

import (
	"time"

	"github.com/redis/go-redis/v9"
)

// PoolObservation is a client-wide delta over a measurement window, not a
// per-command attribution. In particular, go-redis counts only successful
// pool waits and pool-specific timeouts, not context-canceled waits.
type PoolObservation struct {
	Waits, Timeouts, Misses, Unusable, Stale uint32
	WaitMillis                               uint64
}

func ObservePool(before, after *redis.PoolStats) PoolObservation {
	if before == nil || after == nil {
		return PoolObservation{}
	}
	delta := func(a, b uint32) uint32 {
		if b < a {
			return 0
		}
		return b - a
	}
	var wait uint64
	if after.WaitDurationNs >= before.WaitDurationNs && before.WaitDurationNs >= 0 {
		wait = uint64((after.WaitDurationNs - before.WaitDurationNs) / int64(time.Millisecond))
	}
	return PoolObservation{
		Waits:      delta(before.WaitCount, after.WaitCount),
		Timeouts:   delta(before.Timeouts, after.Timeouts),
		Misses:     delta(before.Misses, after.Misses),
		Unusable:   delta(before.Unusable, after.Unusable),
		Stale:      delta(before.StaleConns, after.StaleConns),
		WaitMillis: wait,
	}
}

func (o PoolObservation) Signals() []string {
	var out []string
	if o.Waits > 0 {
		out = append(out, "completed_wait")
	}
	if o.Timeouts > 0 {
		out = append(out, "pool_timeout")
	}
	if o.Misses > 0 {
		out = append(out, "miss")
	}
	if o.Unusable > 0 {
		out = append(out, "unusable")
	}
	if o.Stale > 0 {
		out = append(out, "stale")
	}
	if len(out) == 0 {
		return []string{"none"}
	}
	return out
}
