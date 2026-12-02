package app

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"net/http"
	"os"
	"runtime"
	"strings"
	"time"

	"github.com/example/sistemaemgo/internal/config"
	"github.com/example/sistemaemgo/internal/httpapi"
	"github.com/example/sistemaemgo/internal/modules"
	fiscapp "github.com/example/sistemaemgo/internal/modules/fiscal/application"
	"github.com/example/sistemaemgo/internal/platform/observability"
	"github.com/exaring/otelpgx"
	"github.com/jackc/pgx/v5/pgxpool"
	"github.com/redis/go-redis/extra/redisotel/v9"
	"github.com/redis/go-redis/v9"
)

type App struct {
	DB                *pgxpool.Pool
	Redis             *redis.Client
	Router            http.Handler
	telemetryShutdown func(context.Context) error
	logger            *slog.Logger
}

func New(ctx context.Context, cfg config.Config, logger *slog.Logger) (*App, error) {
	if cfg.DatabaseURL == "" {
		return nil, startupFailure(StartupConfig, errors.New("DATABASE_URL is required"))
	}
	if cfg.JWTSecret == "" {
		return nil, startupFailure(StartupConfig, errors.New("JWT_SECRET is required"))
	}

	telemetryShutdown, err := observability.Setup(ctx, cfg, logger)
	if err != nil {
		return nil, startupFailure(StartupTelemetry, err)
	}

	poolCfg, err := pgxpool.ParseConfig(cfg.DatabaseURL)
	if err != nil {
		_ = telemetryShutdown(ctx)
		return nil, startupFailure(StartupPostgresConfig, err)
	}
	if cfg.OTelEnabled {
		poolCfg.ConnConfig.Tracer = otelpgx.NewTracer()
	}
	pool, err := pgxpool.NewWithConfig(ctx, poolCfg)
	if err != nil {
		_ = telemetryShutdown(ctx)
		return nil, startupFailure(StartupPostgresPool, err)
	}
	localStartup := runtime.GOOS == "windows" && cfg.IsProdLike() &&
		strings.TrimSpace(os.Getenv("ESTERIUM_WEB_DIR")) != "" &&
		strings.TrimSpace(os.Getenv("ESTERIUM_MIGRATIONS_DIR")) != ""
	pgPing := pool.Ping
	if localStartup && localPostgresStartup(&poolCfg.ConnConfig.Config) {
		pgPing = func(ctx context.Context) error {
			return waitForStartupPing(ctx, localStartupPingBudget, localStartupPingInterval, true, pool.Ping)
		}
	}
	if err := pgPing(ctx); err != nil {
		pool.Close()
		_ = telemetryShutdown(ctx)
		return nil, startupFailure(StartupPostgresPing, err)
	}

	migrationDir := strings.TrimSpace(os.Getenv("ESTERIUM_MIGRATIONS_DIR"))
	if cfg.IsProdLike() && strings.TrimSpace(os.Getenv("ESTERIUM_WEB_DIR")) != "" && migrationDir == "" {
		pool.Close()
		_ = telemetryShutdown(ctx)
		return nil, startupFailure(StartupSchema, errors.New("local SPA production startup requires ESTERIUM_MIGRATIONS_DIR"))
	}
	if migrationDir != "" {
		var version int
		var dirty bool
		if err := pool.QueryRow(ctx, "SELECT version, dirty FROM schema_migrations LIMIT 1").Scan(&version, &dirty); err != nil {
			pool.Close()
			_ = telemetryShutdown(ctx)
			return nil, startupFailure(StartupSchema, fmt.Errorf("cannot verify installed PostgreSQL schema version: %w", err))
		}
		if err := verifyLocalSchemaVersion(version, dirty, migrationDir); err != nil {
			pool.Close()
			_ = telemetryShutdown(ctx)
			return nil, startupFailure(StartupSchema, err)
		}
	}

	var rdb *redis.Client
	if !cfg.DisableRedis {
		var opts *redis.Options
		if cfg.RedisURL != "" {
			opts, err = redis.ParseURL(cfg.RedisURL)
			if err != nil {
				pool.Close()
				_ = telemetryShutdown(ctx)
				return nil, startupFailure(StartupRedisConfig, err)
			}
		} else {
			opts = &redis.Options{
				Addr:     cfg.RedisAddr,
				Password: cfg.RedisPassword,
				DB:       cfg.RedisDB,
			}
		}
		if err := configureRedisTLS(cfg, opts); err != nil {
			pool.Close()
			_ = telemetryShutdown(ctx)
			return nil, startupFailure(StartupRedisTLS, err)
		}
		retryLocalRedis := localStartup && localRedisStartup(opts.Network, opts.Addr)
		if retryLocalRedis {
			// Honor the request context deadline during local startup and
			// subsequent operations. Keep existing TLS/auth configuration.
			opts.ContextTimeoutEnabled = true
			configureLocalRedisStartupDialer(opts)
			configureLocalGarnetTransport(opts)
		}
		rdb = redis.NewClient(opts)
		if cfg.OTelEnabled {
			if err := redisotel.InstrumentTracing(rdb); err != nil {
				pool.Close()
				_ = rdb.Close()
				_ = telemetryShutdown(ctx)
				return nil, startupFailure(StartupRedisTelemetry, err)
			}
		}
		ping := func(ctx context.Context) error { return rdb.Ping(ctx).Err() }
		var pingErr error
		if retryLocalRedis {
			pingErr = waitForStartupPing(ctx, localRedisStartupPingBudget, localStartupPingInterval, false, ping)
		} else {
			pingCtx, cancel := context.WithTimeout(ctx, 5*time.Second)
			pingErr = ping(pingCtx)
			cancel()
		}
		if pingErr != nil {
			if retryLocalRedis {
				logger.Warn("local Redis startup ping failed", slog.String("reason", redisStartupPingFailureKind(pingErr)))
			}
			pool.Close()
			_ = rdb.Close()
			_ = telemetryShutdown(ctx)
			return nil, startupFailure(StartupRedisPing, pingErr)
		}
		if cfg.IsProdLike() {
			if securityErr := verifyRedisSecurityPrimitives(ctx, rdb); securityErr != nil {
				pool.Close()
				_ = rdb.Close()
				_ = telemetryShutdown(ctx)
				return nil, startupFailure(StartupRedisSecurity, fmt.Errorf("redis security contract failed, refusing to start: %w", securityErr))
			}
			if securityErr := verifyRedisSessionFamilies(ctx, rdb); securityErr != nil {
				pool.Close()
				_ = rdb.Close()
				_ = telemetryShutdown(ctx)
				return nil, startupFailure(StartupRedisSecurity, fmt.Errorf("redis session family contract failed, refusing to start: %w", securityErr))
			}
		}
	} else if cfg.IsProdLike() {
		pool.Close()
		_ = telemetryShutdown(ctx)
		return nil, startupFailure(StartupRedisConfig, errors.New("redis is required in staging/prod because refresh token rotation depends on it"))
	} else {
		logger.Warn("redis_disabled_dev_mode", slog.String("impact", "refresh tokens and optional caches are unavailable"))
	}

	startIdempotencyMaintenance(ctx, pool, logger)
	// Only reconciles local fiscal dispatch diagnostics. Never reserves or transmits.
	fiscapp.StartFiscalDispatchReconciliation(ctx, pool, logger)
	// Local inspections use expiring database leases; no SEFAZ traffic.
	fiscapp.StartFiscalPreflightDiagnostics(ctx, pool, logger)
	// Submitted NFC-e gets a durable *consultation-only* recovery plan.
	// This loop never contacts SEFAZ, resends XML or marks fiscal outcomes.
	fiscapp.StartNFCeConsultationPlanner(ctx, pool, logger)

	mods := modules.New(cfg, pool, rdb, logger)
	// Explicit opt-in for homologation only. No certificate, schema bundle
	// or deployment enablement means no worker and zero SEFAZ traffic.
	if cfg.NFCeAutoHomologationEnabled {
		if !mods.Fiscal.NFCeHomologationAutomationReady() {
			pool.Close()
			if rdb != nil {
				_ = rdb.Close()
			}
			_ = telemetryShutdown(ctx)
			return nil, startupFailure(StartupFiscal, errors.New("NFC-e auto homologation requires working signing, XSD, SEFAZ and processed XML adapters"))
		}
		fiscapp.StartAutomaticNFCeHomologation(ctx, pool, mods.Fiscal, logger)
		fiscapp.StartAutomaticNFCeConsultation(ctx, pool, mods.Fiscal, logger)
	}
	router := httpapi.NewRouter(cfg, mods, logger)

	return &App{DB: pool, Redis: rdb, Router: router, telemetryShutdown: telemetryShutdown, logger: logger}, nil
}

func (a *App) Close() {
	if a.telemetryShutdown != nil {
		shutdownCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_ = a.telemetryShutdown(shutdownCtx)
	}
	if a.DB != nil {
		a.DB.Close()
	}
	if a.Redis != nil {
		_ = a.Redis.Close()
	}
}

const (
	idempotencyRetention = 30 * 24 * time.Hour
	idempotencyBatchSize = 2000
)

var idempotencyRetentionTables = []string{
	"idempotency_keys",
	"procurement_idempotency_keys",
	"return_idempotency_keys",
	"finance_idempotency_keys",
}

func startIdempotencyMaintenance(ctx context.Context, pool *pgxpool.Pool, logger *slog.Logger) {
	run := func() {
		maintenanceCtx, cancel := context.WithTimeout(ctx, 15*time.Second)
		defer cancel()

		for _, table := range idempotencyRetentionTables {
			query := fmt.Sprintf(`
				WITH doomed AS (
					SELECT id
					FROM %s
					WHERE created_at < now() - ($1::bigint * interval '1 second')
					ORDER BY created_at
					LIMIT $2
				)
				DELETE FROM %s k
				USING doomed
				WHERE k.id=doomed.id
			`, table, table)

			for batch := 0; batch < 5; batch++ {
				tag, err := pool.Exec(
					maintenanceCtx,
					query,
					int64(idempotencyRetention/time.Second),
					idempotencyBatchSize,
				)
				if err != nil {
					if maintenanceCtx.Err() == nil {
						logger.Warn(
							"idempotency_retention_cleanup_failed",
							slog.String("table", table),
							slog.Any("err", err),
						)
					}
					break
				}
				if tag.RowsAffected() < idempotencyBatchSize {
					break
				}
			}
			if maintenanceCtx.Err() != nil {
				return
			}
		}
	}

	run()
	go func() {
		ticker := time.NewTicker(time.Hour)
		defer ticker.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-ticker.C:
				run()
			}
		}
	}()
}
