package app

import (
	"context"
	"errors"
	"fmt"
	"os"
	"runtime"
	"strings"
	"time"

	"github.com/example/sistemaemgo/internal/config"
	"github.com/jackc/pgx/v5/pgxpool"
	"github.com/redis/go-redis/v9"
)

// CheckLocalDependencies verifies the live PostgreSQL schema and real Redis
// atomic security contract without serving requests, starting background
// workers, applying migrations, reading business data or contacting SEFAZ.
// The Redis check writes only uniquely named short-lived synthetic keys.
func CheckLocalDependencies(parent context.Context, cfg config.Config) (result error) {
	started := time.Now()
	phase := "config"
	defer func() {
		if result != nil {
			result = &dependencyPreflightFailure{phase: phase, elapsed: time.Since(started), cause: result}
		}
	}()
	if cfg.DatabaseURL == "" {
		return errors.New("PostgreSQL connection is not configured")
	}
	if cfg.DisableRedis {
		return errors.New("Redis security backend must be enabled for the readiness check")
	}
	if cfg.RedisURL == "" && cfg.RedisAddr == "" {
		return errors.New("Redis security backend is not configured")
	}

	ctx, cancel := context.WithTimeout(parent, 20*time.Second)
	defer cancel()

	phase = "postgres-config"
	pgConfig, err := pgxpool.ParseConfig(cfg.DatabaseURL)
	if err != nil {
		return errors.New("PostgreSQL connection configuration is invalid")
	}
	phase = "postgres-pool"
	pool, err := pgxpool.NewWithConfig(ctx, pgConfig)
	if err != nil {
		return errors.New("PostgreSQL pool could not be initialized")
	}
	defer pool.Close()
	phase = "postgres-ping"
	if err := pool.Ping(ctx); err != nil {
		return fmt.Errorf("PostgreSQL is unavailable or its TLS identity is untrusted: %w", err)
	}
	phase = "postgres-migrations"
	var version int
	var dirty bool
	if err := pool.QueryRow(ctx, "SELECT version, dirty FROM schema_migrations LIMIT 1").Scan(&version, &dirty); err != nil {
		return fmt.Errorf("PostgreSQL migrations table is unavailable: %w", err)
	}
	if version <= 0 || dirty {
		return fmt.Errorf("PostgreSQL migrations are incomplete or dirty (version=%d, dirty=%v)", version, dirty)
	}
	phase = "postgres-schema-version"
	dir := strings.TrimSpace(os.Getenv("ESTERIUM_MIGRATIONS_DIR"))
	if dir == "" && cfg.IsProdLike() && strings.TrimSpace(os.Getenv("ESTERIUM_WEB_DIR")) != "" {
		return errors.New("local installation requires ESTERIUM_MIGRATIONS_DIR to verify the installed schema version")
	}
	if dir != "" {
		if err := verifyLocalSchemaVersion(version, dirty, dir); err != nil {
			return err
		}
	}
	// Schema-only checks: do not select customer, financial or fiscal contents.
	required := []string{
		"companies", "users", "products", "sales", "sale_items", "payments",
		"audit_logs", "nfce_configs", "fiscal_document_sequences",
		"sale_fiscal_intents", "schema_migrations",
	}
	phase = "postgres-schema-tables"
	var present int
	if err := pool.QueryRow(ctx, `SELECT count(*) FROM information_schema.tables
		WHERE table_schema='public' AND table_name=ANY($1)`, required).Scan(&present); err != nil {
		return fmt.Errorf("PostgreSQL required schema inspection failed: %w", err)
	}
	if present != len(required) {
		return fmt.Errorf("PostgreSQL schema is incomplete: %d of %d critical tables found", present, len(required))
	}

	phase = "redis-config"
	var options *redis.Options
	if cfg.RedisURL != "" {
		options, err = redis.ParseURL(cfg.RedisURL)
		if err != nil {
			return errors.New("Redis TLS connection configuration is invalid")
		}
	} else {
		options = &redis.Options{
			Addr: cfg.RedisAddr, Password: cfg.RedisPassword, DB: cfg.RedisDB,
		}
	}
	phase = "redis-tls-config"
	if err := configureRedisTLS(cfg, options); err != nil {
		return fmt.Errorf("Redis pinned TLS certificate verification configuration failed: %w", err)
	}
	// Use the same transport as the actual installed Windows runtime.
	// Do not add retries to the bounded dependency checks.
	configureInstalledLocalRedisTransport(
		installedLocalStartup(runtime.GOOS, cfg.IsProdLike(),
			os.Getenv("ESTERIUM_WEB_DIR"), os.Getenv("ESTERIUM_MIGRATIONS_DIR")), options)
	client := redis.NewClient(options)
	defer client.Close()
	phase = "redis-ping"
	if err := client.Ping(ctx).Err(); err != nil {
		return fmt.Errorf("Redis is unavailable or its TLS identity is untrusted: %w", err)
	}
	phase = "redis-atomic-security"
	if err := verifyRedisSecurityPrimitives(ctx, client); err != nil {
		return fmt.Errorf("Redis atomic session and rate-limit contract rejected: %w", err)
	}
	phase = "redis-session-families"
	if err := verifyRedisSessionFamilies(ctx, client); err != nil {
		return fmt.Errorf("Redis session family contract rejected: %w", err)
	}
	return nil
}

// dependencyPreflightFailure retains the original error for internal callers.
// Never log its Error() or cause; only export bounded diagnostic fields.
type dependencyPreflightFailure struct {
	phase   string
	elapsed time.Duration
	cause   error
}

func (e *dependencyPreflightFailure) Error() string { return e.cause.Error() }
func (e *dependencyPreflightFailure) Unwrap() error { return e.cause }

// DependencyPreflightDiagnostic returns fixed labels and total elapsed time.
// It does not expose underlying error text, configuration, or connection data.
func DependencyPreflightDiagnostic(err error) (phase, reason string, elapsedMS int64) {
	var failure *dependencyPreflightFailure
	if !errors.As(err, &failure) || failure == nil {
		return "unknown", "rejected", 0
	}
	switch failure.phase {
	case "config", "postgres-config", "postgres-pool", "postgres-ping",
		"postgres-migrations", "postgres-schema-version", "postgres-schema-tables",
		"redis-config", "redis-tls-config", "redis-ping", "redis-atomic-security",
		"redis-session-families":
		phase = failure.phase
	default:
		phase = "unknown"
	}
	reason = "rejected"
	switch {
	case errors.Is(failure.cause, context.DeadlineExceeded):
		reason = "deadline"
	case errors.Is(failure.cause, context.Canceled):
		reason = "canceled"
	}
	return phase, reason, failure.elapsed.Milliseconds()
}
