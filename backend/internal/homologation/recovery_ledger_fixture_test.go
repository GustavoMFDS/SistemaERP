//go:build recovery_ledger_fixture

package homologation

import (
	"context"
	"crypto/sha256"
	"os"
	"runtime"
	"sync"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5/pgxpool"
)

// This experiment has no production call sites and never touches user,
// credential, company or operational tables. Use a dedicated hosted fixture.
func TestRecoveryLedgerPersistenceFixture(t *testing.T) {
	if os.Getenv("GITHUB_ACTIONS") != "true" || os.Getenv("RUNNER_ENVIRONMENT") != "github-hosted" ||
		runtime.GOOS != "linux" || os.Getenv("ESTERIUM_RECOVERY_LEDGER_DISPOSABLE") != "1" {
		t.Skip("requires dedicated GitHub-hosted disposable recovery ledger fixture")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 45*time.Second)
	defer cancel()
	cfg, err := pgxpool.ParseConfig(os.Getenv("ESTERIUM_RECOVERY_LEDGER_FIXTURE_DSN"))
	if err != nil || cfg.ConnConfig.Host != "127.0.0.1" || cfg.ConnConfig.Port != 55435 ||
		cfg.ConnConfig.Database != "esterium_recovery_ledger_fixture" || cfg.ConnConfig.User != "ledger_fixture" {
		t.Fatal("unexpected disposable database configuration")
	}
	cfg.MaxConns = 8
	db, err := pgxpool.NewWithConfig(ctx, cfg)
	if err != nil {
		t.Fatal("open disposable database")
	}
	defer func() { db.Close() }()
	var actualDB, actualUser string
	var empty bool
	if err := db.QueryRow(ctx, "SELECT current_database(),current_user,NOT EXISTS (SELECT 1 FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace WHERE n.nspname='public')").Scan(&actualDB, &actualUser, &empty); err != nil ||
		actualDB != "esterium_recovery_ledger_fixture" || actualUser != "ledger_fixture" || !empty {
		t.Fatal("disposable empty database not confirmed")
	}
	_, err = db.Exec(ctx, `CREATE TABLE public.recovery_review_fixture (
   operation_id uuid PRIMARY KEY,
   scope_digest bytea NOT NULL CHECK (octet_length(scope_digest)=32),
   state text NOT NULL CHECK (state IN ('in_progress','committed','aborted'))
 )`)
	if err != nil {
		t.Fatal("create isolated ledger fixture")
	}
	// Persist a reservation before any hypothetical side effect. ON CONFLICT
	// never rewrites existing scope or terminal status. This is only a fixture.
	reserve := func(db *pgxpool.Pool, id uuid.UUID, digest [32]byte) (bool, error) {
		tag, err := db.Exec(ctx, `INSERT INTO public.recovery_review_fixture(operation_id,scope_digest,state)
   VALUES ($1,$2,'in_progress') ON CONFLICT (operation_id) DO NOTHING`, id, digest[:])
		return tag.RowsAffected() == 1, err
	}
	finish := func(db *pgxpool.Pool, id uuid.UUID, digest [32]byte, state string) (bool, error) {
		tag, err := db.Exec(ctx, `UPDATE public.recovery_review_fixture SET state=$3
   WHERE operation_id=$1 AND scope_digest=$2 AND state='in_progress'
   AND $3 IN ('committed','aborted')`, id, digest[:], state)
		return tag.RowsAffected() == 1, err
	}
	digest := sha256.Sum256([]byte("public synthetic scope"))
	wrong := sha256.Sum256([]byte("different synthetic scope"))
	id := uuid.New()
	var wg sync.WaitGroup
	type result struct {
		acquired bool
		err      error
	}
	results := make(chan result, 8)
	for i := 0; i < 8; i++ {
		wg.Add(1)
		go func() { defer wg.Done(); ok, err := reserve(db, id, digest); results <- result{ok, err} }()
	}
	wg.Wait()
	close(results)
	winners := 0
	for r := range results {
		if r.err != nil {
			t.Fatal("reservation failed")
		}
		if r.acquired {
			winners++
		}
	}
	if winners != 1 {
		t.Fatalf("wanted one winner, got %d", winners)
	}
	t.Log("PASS: eight concurrent reservations have one winner")
	// A new pool proves the reservation is not process-local memory.
	db.Close()
	db, err = pgxpool.NewWithConfig(ctx, cfg)
	if err != nil {
		t.Fatal("reopen fixture database")
	}
	var state string
	if err := db.QueryRow(ctx, "SELECT state FROM public.recovery_review_fixture WHERE operation_id=$1", id).Scan(&state); err != nil || state != "in_progress" {
		t.Fatal("reservation not persisted")
	}
	if ok, err := reserve(db, id, wrong); err != nil || ok {
		t.Fatal("scope substitution not refused")
	}
	if ok, err := finish(db, id, wrong, "committed"); err != nil || ok {
		t.Fatal("wrong scope finalization not refused")
	}
	if ok, err := finish(db, id, digest, "in_progress"); err != nil || ok {
		t.Fatal("invalid transition not refused")
	}
	t.Log("PASS: reconnect preserves reservation and refuses scope substitution")
	if ok, err := finish(db, id, digest, "committed"); err != nil || !ok {
		t.Fatal("commit transition failed")
	}
	if ok, err := reserve(db, id, digest); err != nil || ok {
		t.Fatal("committed replay not refused")
	}
	if ok, err := finish(db, id, digest, "aborted"); err != nil || ok {
		t.Fatal("terminal state rewritten")
	}
	abortID := uuid.New()
	if ok, err := reserve(db, abortID, digest); err != nil || !ok {
		t.Fatal("abort reservation failed")
	}
	if ok, err := finish(db, abortID, digest, "aborted"); err != nil || !ok {
		t.Fatal("abort transition failed")
	}
	if ok, err := reserve(db, abortID, digest); err != nil || ok {
		t.Fatal("aborted replay not refused")
	}
	t.Log("PASS: committed and aborted IDs cannot be reused")
	// A rolled-back reservation cannot be considered authorized; no side effect
	// is permitted until the separate reservation commit is positively known.
	rollbackID := uuid.New()
	tx, err := db.Begin(ctx)
	if err != nil {
		t.Fatal("begin rollback fixture")
	}
	defer tx.Rollback(ctx)
	if _, err := tx.Exec(ctx, "INSERT INTO public.recovery_review_fixture VALUES ($1,$2,'in_progress')", rollbackID, digest[:]); err != nil {
		t.Fatal("insert rollback fixture")
	}
	if err := tx.Rollback(ctx); err != nil {
		t.Fatal("rollback fixture")
	}
	var count int
	if err := db.QueryRow(ctx, "SELECT count(*) FROM public.recovery_review_fixture WHERE operation_id=$1", rollbackID).Scan(&count); err != nil || count != 0 {
		t.Fatal("rolled back entry persisted")
	}
	if classifyRecoveryReplay(recoveryLedgerUnknown) != recoveryReviewInspect || classifyRecoveryReplay(recoveryLedgerInProgress) != recoveryReviewInspect {
		t.Fatal("uncertain state must require reconciliation")
	}
	t.Log("PASS: rollback and ambiguous outcomes remain distinct")
}
