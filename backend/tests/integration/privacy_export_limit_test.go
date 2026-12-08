//go:build integration

package integration_test

import (
	"context"
	"errors"
	"os"
	"testing"
	"time"

	"github.com/example/sistemaemgo/internal/modules/audit"
	"github.com/example/sistemaemgo/internal/modules/common"
	privacyapp "github.com/example/sistemaemgo/internal/modules/privacy/application"
	privacyinfra "github.com/example/sistemaemgo/internal/modules/privacy/infrastructure"
	"github.com/jackc/pgx/v5/pgxpool"
)

func TestPrivacyExportLimitAndAuditCommit(t *testing.T) {
	if os.Getenv("GITHUB_ACTIONS") != "true" || os.Getenv("RUNNER_ENVIRONMENT") != "github-hosted" {
		t.Skip("requires hosted disposable integration database")
	}
	cfg, err := pgxpool.ParseConfig(os.Getenv("TEST_DATABASE_URL"))
	if err != nil || cfg.ConnConfig.Host != "localhost" || cfg.ConnConfig.Port != 5433 || cfg.ConnConfig.Database != "sistemaemgo" {
		t.Fatal("unexpected integration database configuration")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	pool, err := pgxpool.NewWithConfig(ctx, cfg)
	if err != nil {
		t.Fatal("integration database unavailable")
	}
	defer pool.Close()

	var tenant, actor string
	if err := pool.QueryRow(ctx, `
		SELECT ut.tenant_id::text, ut.user_id::text
		FROM user_tenants ut JOIN users u ON u.id=ut.user_id
		WHERE ut.active AND u.active ORDER BY ut.created_at, ut.user_id LIMIT 1
	`).Scan(&tenant, &actor); err != nil {
		t.Fatal(err)
	}
	var customer, request string
	if err := pool.QueryRow(ctx, `
		INSERT INTO customers(tenant_id, name)
		VALUES ($1,'Synthetic RC1 export limit') RETURNING id::text
	`, tenant).Scan(&customer); err != nil {
		t.Fatal(err)
	}
	defer func() {
		cleanup, done := context.WithTimeout(context.Background(), 15*time.Second)
		defer done()
		if request != "" {
			if _, err := pool.Exec(cleanup, "DELETE FROM audit_logs WHERE tenant_id=$1 AND resource_id=$2 AND action='privacy.subject.export'", tenant, request); err != nil {
				t.Error(err)
			}
		}
		if _, err := pool.Exec(cleanup, "DELETE FROM data_subject_requests WHERE tenant_id=$1 AND subject_type='customer' AND subject_id=$2", tenant, customer); err != nil {
			t.Error(err)
		}
		if _, err := pool.Exec(cleanup, "DELETE FROM customers WHERE tenant_id=$1 AND id=$2", tenant, customer); err != nil {
			t.Error(err)
		}
	}()
	if err := pool.QueryRow(ctx, `
		INSERT INTO data_subject_requests(tenant_id, subject_type, subject_id, request_type, status, created_by_user_id)
		VALUES ($1,'customer',$2,'export','in_progress',$3) RETURNING id::text
	`, tenant, customer, actor).Scan(&request); err != nil {
		t.Fatal(err)
	}
	addRequests := func(n int) {
		t.Helper()
		if _, err := pool.Exec(ctx, `
			INSERT INTO data_subject_requests(tenant_id, subject_type, subject_id, request_type, status, created_by_user_id)
			SELECT $1,'customer',$2,'export','in_progress',$3 FROM generate_series(1,$4::int)
		`, tenant, customer, actor, n); err != nil {
			t.Fatal(err)
		}
	}
	assertAudits := func(want int) {
		t.Helper()
		var got int
		if err := pool.QueryRow(ctx, `
			SELECT count(*) FROM audit_logs
			WHERE tenant_id=$1 AND resource_id=$2 AND action='privacy.subject.export'
		`, tenant, request).Scan(&got); err != nil || got != want {
			t.Fatalf("audit count=%d want=%d err=%v", got, want, err)
		}
	}
	svc := privacyapp.NewService(privacyinfra.NewRepo(pool))
	event := audit.Event{ActorUserID: actor, RequestID: "rc1-export-limit"}
	addRequests(199)
	badEvent := event
	badEvent.IP = "invalid-inet"
	if data, err := svc.ExportSubjectData(ctx, tenant, request, badEvent); err == nil || data != nil {
		t.Fatal("audit failure must prevent data release")
	}
	assertAudits(0)
	data, err := svc.ExportSubjectData(ctx, tenant, request, event)
	if err != nil {
		t.Fatal(err)
	}
	requests, ok := data["requests"].([]map[string]any)
	if !ok || len(requests) != 200 || data["id"] != customer {
		t.Fatal("exact-limit export not complete")
	}
	assertAudits(1)
	addRequests(1)
	if data, err := svc.ExportSubjectData(ctx, tenant, request, event); !errors.Is(err, privacyapp.ErrExportLimit) || data != nil {
		t.Fatalf("overflow must refuse without data: %v", err)
	}
	assertAudits(1)

	// Restore the exact bounded fixture before testing cancellation so the
	// overflow guard cannot mask the concurrency contract.
	if _, err := pool.Exec(ctx, `DELETE FROM data_subject_requests WHERE id=(SELECT id FROM data_subject_requests WHERE tenant_id=$1 AND subject_type='customer' AND subject_id=$2 AND id<>$3 ORDER BY id LIMIT 1)`, tenant, customer, request); err != nil {
		t.Fatal(err)
	}
	// A competing cancellation must not permit a stale snapshot to release data.
	tx, err := pool.Begin(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer tx.Rollback(context.Background())
	if _, err := tx.Exec(ctx, "UPDATE data_subject_requests SET status='cancelled' WHERE tenant_id=$1 AND id=$2", tenant, request); err != nil {
		t.Fatal(err)
	}
	type exportResult struct {
		data map[string]any
		err error
	}
	result := make(chan exportResult, 1)
	go func() {
		data, err := svc.ExportSubjectData(ctx, tenant, request, event)
		result <- exportResult{data: data, err: err}
	}()
	select {
	case got := <-result:
		t.Fatalf("export returned before cancellation committed: %v", got.err)
	case <-time.After(150 * time.Millisecond):
	}
	if err := tx.Commit(ctx); err != nil {
		t.Fatal(err)
	}
	select {
	case got := <-result:
		if got.data != nil || !errors.Is(got.err, common.ErrConflict) {
			t.Fatalf("cancelled export returned data or unexpected error: %v", got.err)
		}
	case <-ctx.Done():
		t.Fatal("export did not resume after cancellation")
	}
	assertAudits(1)
}
