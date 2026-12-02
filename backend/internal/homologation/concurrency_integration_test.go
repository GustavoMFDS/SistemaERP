//go:build integration

package homologation

import (
	"context"
	"errors"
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
	pool := openGuardedDisposablePool(t)
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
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

// TestFixtureRefusalPreservesCashAndSaleRows runs against the same guarded
// disposable fixture. It proves that open cash blocks lifecycle changes, and
// that closed cash plus a synthetic sale are preserved when strict lifecycle
// inspection refuses the populated state. It never touches a user database.
func TestFixtureRefusalPreservesCashAndSaleRows(t *testing.T) {
	pool := openGuardedDisposablePool(t)
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	fixture := ids()
	var registerID, productID string
	if err := pool.QueryRow(ctx, "SELECT id::text FROM cash_registers WHERE tenant_id=$1", fixture.companyB).Scan(&registerID); err != nil || registerID == "" {
		t.Fatal("expected synthetic company-B cash register is unavailable")
	}
	if err := pool.QueryRow(ctx, "SELECT id::text FROM products WHERE tenant_id=$1 AND sku='SYNTHETIC-B-001'", fixture.companyB).Scan(&productID); err != nil || productID == "" {
		t.Fatal("expected synthetic company-B product is unavailable")
	}
	if snapshot, err := Inspect(ctx, pool); err != nil || snapshot.Membership != StateActive {
		t.Fatalf("test requires an active fixture; membership=%q error=%v", snapshot.Membership, err)
	}

	var cashSessionID string
	err := pool.QueryRow(ctx, "INSERT INTO cash_sessions (cash_register_id, opened_by_user_id, opened_at, opening_amount, status, notes, tenant_id) VALUES ($1,$2,now(),0,'open','codex-rev02-cash',$3) RETURNING id::text",
		registerID, fixture.sharedUser, fixture.companyB).Scan(&cashSessionID)
	if err != nil || cashSessionID == "" {
		t.Fatal("synthetic open cash session could not be created in disposable PostgreSQL")
	}
	t.Cleanup(func() {
		cleanupCtx, cleanupCancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cleanupCancel()
		if _, err := pool.Exec(cleanupCtx, "DELETE FROM sales WHERE cash_session_id=$1", cashSessionID); err != nil {
			t.Errorf("could not remove test-owned disposable sales: %v", err)
		}
		if _, err := pool.Exec(cleanupCtx, "DELETE FROM cash_sessions WHERE id=$1", cashSessionID); err != nil {
			t.Errorf("could not remove test-owned disposable cash session: %v", err)
		}
	})

	for _, action := range []Action{ActionSuspend, ActionRevoke} {
		if _, err := ChangeMembership(ctx, pool, action); !errors.Is(err, ErrOpenCash) {
			t.Fatalf("%s with open synthetic cash error=%v, want ErrOpenCash", action, err)
		}
		assertCashAndMembershipUnchanged(t, ctx, pool, cashSessionID, "open")
	}

	if _, err := pool.Exec(ctx, "UPDATE cash_sessions SET status='closed', closed_at=now(), closing_amount=0, closed_by_user_id=$2 WHERE id=$1", cashSessionID, fixture.sharedUser); err != nil {
		t.Fatal("test-owned synthetic cash session could not be closed")
	}
	for _, action := range []Action{ActionSuspend, ActionRevoke} {
		if _, err := ChangeMembership(ctx, pool, action); !errors.Is(err, ErrFixtureConflict) {
			t.Fatalf("%s with preserved closed cash error=%v, want ErrFixtureConflict", action, err)
		}
		assertCashAndMembershipUnchanged(t, ctx, pool, cashSessionID, "closed")
	}

	var saleID string
	err = pool.QueryRow(ctx, "INSERT INTO sales (cash_session_id, status, subtotal, discount_value, total, profit_estimated, created_by_user_id, finalized_at, tenant_id) VALUES ($1,'finalized',1,0,1,0,$2,now(),$3) RETURNING id::text",
		cashSessionID, fixture.sharedUser, fixture.companyB).Scan(&saleID)
	if err != nil || saleID == "" {
		t.Fatal("synthetic non-fiscal sale could not be created in disposable PostgreSQL")
	}
	if _, err := pool.Exec(ctx, "INSERT INTO sale_items (sale_id, product_id, tenant_id, qty, unit_price, discount_value, subtotal, cost_unit) VALUES ($1,$2,$3,1,1,0,1,0)", saleID, productID, fixture.companyB); err != nil {
		t.Fatal("synthetic sale item could not be created in disposable PostgreSQL")
	}
	if _, err := pool.Exec(ctx, "INSERT INTO payments (sale_id, tenant_id, method, amount) VALUES ($1,$2,'cash',1)", saleID, fixture.companyB); err != nil {
		t.Fatal("synthetic sale payment could not be created in disposable PostgreSQL")
	}
	if _, err := ChangeMembership(ctx, pool, ActionSuspend); !errors.Is(err, ErrFixtureConflict) {
		t.Fatalf("suspend with preserved cash and synthetic sale error=%v, want ErrFixtureConflict", err)
	}
	assertCashAndMembershipUnchanged(t, ctx, pool, cashSessionID, "closed")
	var saleCount, itemCount, paymentCount int
	if err := pool.QueryRow(ctx, "SELECT (SELECT count(*) FROM sales WHERE id=$1 AND cash_session_id=$2 AND tenant_id=$3 AND status='finalized' AND total=1), (SELECT count(*) FROM sale_items WHERE sale_id=$1 AND product_id=$4 AND tenant_id=$3 AND qty=1 AND subtotal=1), (SELECT count(*) FROM payments WHERE sale_id=$1 AND tenant_id=$3 AND method='cash' AND amount=1)",
		saleID, cashSessionID, fixture.companyB, productID).Scan(&saleCount, &itemCount, &paymentCount); err != nil || saleCount != 1 || itemCount != 1 || paymentCount != 1 {
		t.Fatalf("refused lifecycle changed synthetic sale state: sales=%d items=%d payments=%d error=%v", saleCount, itemCount, paymentCount, err)
	}
}

func openGuardedDisposablePool(t *testing.T) *pgxpool.Pool {
	t.Helper()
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
	t.Cleanup(pool.Close)
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	if err := pool.Ping(ctx); err != nil {
		t.Fatal("disposable PostgreSQL connection failed")
	}
	return pool
}

func assertCashAndMembershipUnchanged(t *testing.T, ctx context.Context, pool *pgxpool.Pool, cashSessionID, expectedStatus string) {
	t.Helper()
	fixture := ids()
	var status string
	var active bool
	if err := pool.QueryRow(ctx, "SELECT cs.status, ut.active FROM cash_sessions cs CROSS JOIN user_tenants ut WHERE cs.id=$1 AND ut.user_id=$2 AND ut.tenant_id=$3", cashSessionID, fixture.sharedUser, fixture.companyB).Scan(&status, &active); err != nil || status != expectedStatus || !active {
		t.Fatalf("cash or membership changed after refused operation: cash=%q active=%t error=%v", status, active, err)
	}
}
