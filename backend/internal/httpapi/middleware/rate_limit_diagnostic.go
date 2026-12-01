package middleware

import (
	"context"
	"errors"
	"time"

	"github.com/example/sistemaemgo/internal/platform/redisdiag"
	"github.com/prometheus/client_golang/prometheus"
)

var rateLimitBackendFailures = prometheus.NewCounterVec(prometheus.CounterOpts{
	Namespace: "sistemaemgo",
	Subsystem: "security",
	Name:      "rate_limit_backend_failures_total",
	Help:      "Fail-closed rate limiter backend failures by bounded policy and reason.",
}, []string{"policy", "reason"})

// Only fixed internal policies and typed reasons may enter telemetry.
func rateLimitFailureLabels(name string, err error) (string, string) {
	switch name {
	case "auth_login", "auth_login_identifier", "auth_login_ip_identifier", "auth_refresh", "auth_logout", "sales_create", "product_import", "fiscal", "startup_contract":
	default:
		name = "other"
	}
	reason := "backend-error"
	switch {
	case errors.Is(err, context.DeadlineExceeded):
		reason = "deadline"
	case errors.Is(err, context.Canceled):
		reason = "canceled"
	case errors.Is(err, ErrRateLimitUnavailable):
		reason = "unavailable"
	}
	return name, reason
}
func recordRateLimitFailure(name string, err error) {
	metricsOnce.Do(initMetrics)
	policy, reason := rateLimitFailureLabels(name, err)
	rateLimitBackendFailures.WithLabelValues(policy, reason).Inc()
}

var rateLimitBackendDuration = prometheus.NewHistogramVec(prometheus.HistogramOpts{
	Namespace: "sistemaemgo",
	Subsystem: "security",
	Name:      "rate_limit_backend_duration_seconds",
	Help:      "Redis rate limit operation duration including pool wait and transport.",
	Buckets:   []float64{0.005, 0.025, 0.05, 0.1, 0.15, 0.2, 0.5, 1},
}, []string{"policy", "outcome", "pool"})

// Pool state is a point-in-time observation, not attribution of a failure.
// A busy pool can become idle before the command acquires a connection.
func recordRateLimitDuration(name string, err error, elapsed time.Duration, busy bool) {
	metricsOnce.Do(initMetrics)
	policy, outcome := rateLimitFailureLabels(name, err)
	if err == nil {
		outcome = "ok"
	}
	pool := "available"
	if busy {
		pool = "busy"
	}
	rateLimitBackendDuration.WithLabelValues(policy, outcome, pool).Observe(elapsed.Seconds())
}

var rateLimitPoolObservations = prometheus.NewCounterVec(prometheus.CounterOpts{
	Namespace: "sistemaemgo", Subsystem: "security", Name: "rate_limit_failure_pool_observations_total",
	Help: "Client-wide pool signals observed across failed Redis limiter calls; overlapping calls can observe the same signal.",
}, []string{"policy", "reason", "signal"})

func recordRateLimitPoolObservation(name string, err error, obs redisdiag.PoolObservation) {
	metricsOnce.Do(initMetrics)
	policy, reason := rateLimitFailureLabels(name, err)
	for _, signal := range obs.Signals() {
		rateLimitPoolObservations.WithLabelValues(policy, reason, signal).Inc()
	}
}
