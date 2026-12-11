package app

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"testing"
	"time"

	"github.com/example/sistemaemgo/internal/config"
)

func TestCheckLocalDependenciesRejectsUnconfiguredBackends(t *testing.T) {
	cases := []struct {
		name    string
		config  config.Config
		message string
	}{
		{
			name:    "no PostgreSQL",
			config:  config.Config{RedisAddr: "127.0.0.1:6379"},
			message: "PostgreSQL connection is not configured",
		},
		{
			name:    "Redis disabled",
			config:  config.Config{DatabaseURL: "postgres://user:secret@127.0.0.1:5432/db", DisableRedis: true},
			message: "Redis security backend must be enabled",
		},
		{
			name:    "no Redis",
			config:  config.Config{DatabaseURL: "postgres://user:secret@127.0.0.1:5432/db"},
			message: "Redis security backend is not configured",
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			err := CheckLocalDependencies(context.Background(), tc.config)
			if err == nil || !strings.Contains(err.Error(), tc.message) {
				t.Fatalf("expected %q, got %v", tc.message, err)
			}
			phase, reason, elapsed := DependencyPreflightDiagnostic(err)
			if phase != "config" || reason != "rejected" || elapsed < 0 {
				t.Fatalf("unexpected diagnostic: %q %q %d", phase, reason, elapsed)
			}
		})
	}
}

func TestDependencyPreflightDiagnosticBounded(t *testing.T) {
	secret := errors.New("synthetic-secret postgres://user:password@host/db")
	for _, phase := range []string{
		"config", "postgres-config", "postgres-pool", "postgres-ping",
		"postgres-migrations", "postgres-schema-version", "postgres-schema-tables",
		"redis-config", "redis-tls-config", "redis-ping", "redis-atomic-security",
		"redis-session-families",
	} {
		t.Run(phase, func(t *testing.T) {
			err := &dependencyPreflightFailure{phase: phase, elapsed: 123 * time.Millisecond, cause: secret}
			got, reason, elapsed := DependencyPreflightDiagnostic(fmt.Errorf("outer: %w", err))
			if got != phase || reason != "rejected" || elapsed != 123 || !errors.Is(err, secret) {
				t.Fatalf("unexpected diagnostic: %q %q %d", got, reason, elapsed)
			}
		})
	}
	for _, tc := range []struct {
		cause error
		want  string
	}{
		{context.DeadlineExceeded, "deadline"},
		{context.Canceled, "canceled"},
		{secret, "rejected"},
	} {
		err := &dependencyPreflightFailure{phase: "synthetic-secret", cause: fmt.Errorf("wrapped: %w", tc.cause)}
		phase, reason, _ := DependencyPreflightDiagnostic(err)
		if phase != "unknown" || reason != tc.want {
			t.Fatalf("unexpected diagnostic: %q %q", phase, reason)
		}
	}
	phase, reason, elapsed := DependencyPreflightDiagnostic(secret)
	if phase != "unknown" || reason != "rejected" || elapsed != 0 {
		t.Fatal("unexpected unclassified diagnostic")
	}
}

func TestDependencyPreflightInvalidPostgresConfigPhase(t *testing.T) {
	err := CheckLocalDependencies(context.Background(), config.Config{
		DatabaseURL: "postgres://%invalid", RedisAddr: "127.0.0.1:6379",
	})
	phase, reason, _ := DependencyPreflightDiagnostic(err)
	if err == nil || phase != "postgres-config" || reason != "rejected" {
		t.Fatalf("unexpected diagnostic: %q %q", phase, reason)
	}
}
