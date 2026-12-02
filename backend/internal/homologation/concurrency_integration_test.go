//go:build integration

package homologation

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
)

// TestFixtureWriteLockBlocksApplicationDML runs only from the signed fixture
// test on a disposable GitHub-hosted Windows install. It verifies that a
// normal app-role UPDATE waits while the fixture validation/Apply locks are
// held, then completes after the fixture transaction releases them.
func TestFixtureWriteLockBlocksApplicationDML(t *testing.T) {
	if os.Getenv("GITHUB_ACTIONS") != "true" || os.Getenv("RUNNER_ENVIRONMENT") != "github-hosted" || os.Getenv("ESTERIUM_HOMOLOGATION_DISPOSABLE_CI") != "1" {
		t.Skip("requires the guarded disposable GitHub-hosted Windows fixture")
	}
	urlFile := os.Getenv("ESTERIUM_HOMOLOGATION_DATABASE_URL_FILE")
	expectedURLFile := filepath.Join(os.Getenv("ProgramData"), "Esterium", "PostgresApplication", "database-url.secret")
	if urlFile == "" || !strings.EqualFold(filepath.Clean(urlFile), filepath.Clean(expectedURLFile)) {
		t.Fatal("integration test requires the exact protected disposable database URL file")
	}
	info, err := os.Lstat(urlFile)
	if err != nil || !info.Mode().IsRegular() || info.Mode()&os.ModeSymlink != 0 {
		t.Fatal("protected disposable database URL file is not a regular file")
	}
	urlBytes, err := os.ReadFile(urlFile)
	if err != nil {
		t.Fatal("protected disposable database URL file could not be read")
	}
	rawURL := strings.TrimSpace(string(urlBytes))
	clear(urlBytes)
	config, err := ParsePoolConfig(rawURL, false)
	if err != nil {
		t.Fatal("protected database URL did not pass the effective pgx connection gate")
	}
	config.MaxConns = 3
	pool, err := pgxpool.NewWithConfig(context.Background(), config)
	if err != nil {
		t.Fatal("disposable PostgreSQL pool could not be created")
	}
	defer pool.Close()
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	if err := pool.Ping(ctx); err != nil {
		t.Fatal("disposable PostgreSQL connection failed")
	}
	var productID string
	if err := pool.QueryRow(ctx, "SELECT id::text FROM products WHERE sku='SYNTHETIC-A-001'").Scan(&productID); err != nil || productID == "" {
		t.Fatal("expected synthetic application product is unavailable")
	}

	fixtureTx, err := pool.BeginTx(ctx, pgx.TxOptions{IsoLevel: pgx.ReadCommitted})
	if err != nil {
		t.Fatal("fixture lock transaction could not begin")
	}
	defer func() { _ = fixtureTx.Rollback(context.Background()) }()
	if err := lockFixtureTables(ctx, fixtureTx); err != nil {
		t.Fatal("fixture validation/Apply table locks could not be acquired")
	}

	appTx, err := pool.BeginTx(ctx, pgx.TxOptions{IsoLevel: pgx.ReadCommitted})
	if err != nil {
		t.Fatal("app-role write transaction could not begin")
	}
	defer func() { _ = appTx.Rollback(context.Background()) }()
	var appPID int32
	if err := appTx.QueryRow(ctx, "SELECT pg_backend_pid()").Scan(&appPID); err != nil {
		t.Fatal("app-role backend PID could not be read")
	}
	writeDone := make(chan error, 1)
	go func() {
		_, err := appTx.Exec(ctx, "UPDATE public.products SET description=description WHERE id=$1", productID)
		writeDone <- err
	}()

	deadline := time.NewTimer(3 * time.Second)
	ticker := time.NewTicker(25 * time.Millisecond)
	defer deadline.Stop()
	defer ticker.Stop()
	blockedByRelationLock := false
	for !blockedByRelationLock {
		select {
		case err := <-writeDone:
			if err == nil {
				t.Fatal("normal application DML completed while fixture table locks were held")
			}
			t.Fatalf("normal application DML failed before lock release: %v", err)
		case <-deadline.C:
			t.Fatal("normal application DML did not enter PostgreSQL lock wait")
		case <-ticker.C:
			var waitType string
			if err := pool.QueryRow(ctx, "SELECT COALESCE(wait_event_type,'') FROM pg_stat_activity WHERE pid=$1", appPID).Scan(&waitType); err == nil && waitType == "Lock" {
				blockedByRelationLock = true
			}
		}
	}
	if err := fixtureTx.Commit(ctx); err != nil {
		t.Fatal("fixture lock transaction could not commit")
	}
	select {
	case err := <-writeDone:
		if err != nil {
			t.Fatalf("normal application DML did not resume after fixture locks released: %v", err)
		}
	case <-ctx.Done():
		t.Fatal("normal application DML did not resume after fixture locks released")
	}
	if err := appTx.Rollback(ctx); err != nil {
		t.Fatal("test application write could not roll back")
	}
}
