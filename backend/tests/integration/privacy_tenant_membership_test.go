//go:build integration

package integration_test

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"os"
	"testing"
	"time"

	"github.com/example/sistemaemgo/internal/modules/audit"
	authinfra "github.com/example/sistemaemgo/internal/modules/auth/infrastructure"
	"github.com/example/sistemaemgo/internal/modules/common"
	privacyapp "github.com/example/sistemaemgo/internal/modules/privacy/application"
	privacyinfra "github.com/example/sistemaemgo/internal/modules/privacy/infrastructure"
	salesapp "github.com/example/sistemaemgo/internal/modules/sales/application"
	salesinfra "github.com/example/sistemaemgo/internal/modules/sales/infrastructure"
	"github.com/example/sistemaemgo/internal/modules/team"
	"github.com/example/sistemaemgo/internal/platform"
	"github.com/example/sistemaemgo/internal/platform/db"
	"github.com/go-playground/validator/v10"
	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
)

func TestPrivacyUserActionsRespectTenantMembership(t *testing.T) {
	dsn := os.Getenv("TEST_DATABASE_URL")
	if dsn == "" {
		t.Skip("TEST_DATABASE_URL not set")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	pool, err := pgxpool.New(ctx, dsn)
	if err != nil {
		t.Fatal(err)
	}
	defer pool.Close()
	var tenants, users []string
	defer func() {
		cleanup, stop := context.WithTimeout(context.Background(), 10*time.Second)
		defer stop()
		for _, id := range tenants {
			for _, q := range []string{"DELETE FROM audit_logs WHERE tenant_id=$1", "DELETE FROM data_subject_requests WHERE tenant_id=$1", "DELETE FROM consent_records WHERE tenant_id=$1", "DELETE FROM cash_session_reconciliations WHERE tenant_id=$1", "DELETE FROM cash_sessions WHERE tenant_id=$1", "DELETE FROM cash_registers WHERE tenant_id=$1"} {
				if _, err := pool.Exec(cleanup, q, id); err != nil {
					t.Errorf("cleanup privacy audit fixture: %v", err)
				}
			}
		}
		for _, id := range users {
			for _, q := range []string{"DELETE FROM user_tenant_roles WHERE user_id=$1", "DELETE FROM user_tenants WHERE user_id=$1", "DELETE FROM users WHERE id=$1"} {
				if _, err := pool.Exec(cleanup, q, id); err != nil {
					t.Errorf("cleanup user fixture: %v", err)
				}
			}
		}
		for _, id := range tenants {
			if _, err := pool.Exec(cleanup, "DELETE FROM companies WHERE id=$1", id); err != nil {
				t.Errorf("cleanup tenant fixture: %v", err)
			}
		}
	}()
	suffix := time.Now().UnixNano()
	createTenant := func(i int64) string {
		t.Helper()
		var id string
		if err := pool.QueryRow(ctx, "INSERT INTO companies(legal_name,trade_name,cnpj) VALUES ('Privacy CI','Privacy CI',$1) RETURNING id::text", fmt.Sprintf("%014d", (suffix+i)%100000000000000)).Scan(&id); err != nil {
			t.Fatal(err)
		}
		tenants = append(tenants, id)
		return id
	}
	createUser := func(kind string) string {
		t.Helper()
		var id string
		if err := pool.QueryRow(ctx, "INSERT INTO users(email,name,password_hash,active,last_login_at) VALUES ($1,'Privacy fixture','not-a-real-password-hash',true,now()) RETURNING id::text", fmt.Sprintf("privacy-%s-%d@example.invalid", kind, suffix)).Scan(&id); err != nil {
			t.Fatal(err)
		}
		users = append(users, id)
		return id
	}
	link := func(user, tenant string, active bool, role string) {
		t.Helper()
		if _, err := pool.Exec(ctx, "INSERT INTO user_tenants(user_id,tenant_id,active) VALUES ($1,$2,$3)", user, tenant, active); err != nil {
			t.Fatal(err)
		}
		tag, err := pool.Exec(ctx, "INSERT INTO user_tenant_roles(user_id,tenant_id,role_id) SELECT $1,$2,id FROM roles WHERE name=$3", user, tenant, role)
		if err != nil || tag.RowsAffected() != 1 {
			t.Fatalf("link role: %v", err)
		}
	}
	a, b, c := createTenant(0), createTenant(1), createTenant(2)
	shared, exclusive, admin := createUser("shared"), createUser("exclusive"), createUser("admin")
	link(shared, a, true, "cashier")
	link(shared, b, true, "cashier")
	link(exclusive, a, true, "cashier")
	link(admin, a, true, "admin")
	link(admin, b, true, "admin")
	link(admin, c, true, "admin")
	repo := privacyinfra.NewRepo(pool)
	auth := authinfra.NewUsersRepo(pool, false)
	event := func(tenant, action string) audit.Event {
		return audit.Event{TenantID: tenant, ActorUserID: admin, Action: action,
			ResourceType: "data_subject_request", ResourceID: uuid.NewString(), Outcome: "success"}
	}
	// Consent mutations and required audit must commit together.
	svc := privacyapp.NewService(repo)
	consent := privacyapp.ConsentCreateRequest{SubjectType: "user", SubjectID: &shared, Purpose: "Synthetic CI", ConsentTextVersion: "v1", Source: "ci"}
	badAudit := audit.Event{ActorUserID: admin, IP: "invalid-inet-ci"}
	if id, err := svc.RecordConsent(ctx, a, "consent-ci", consent, badAudit); err == nil || id != "" {
		t.Fatal("consent created despite failed audit")
	}
	var consentCount int
	if err := pool.QueryRow(ctx, "SELECT count(*) FROM consent_records WHERE tenant_id=$1", a).Scan(&consentCount); err != nil || consentCount != 0 {
		t.Fatal("consent creation not rolled back")
	}
	goodAudit := audit.Event{ActorUserID: admin}
	unidentified := consent
	unidentified.SubjectID = nil
	if id, err := svc.RecordConsent(ctx, a, "consent-ci-unidentified", unidentified, goodAudit); id != "" || !errors.Is(err, common.ErrValidation) {
		t.Fatalf("unidentified consent accepted through service: id=%q err=%v", id, err)
	}
	consentEvent := audit.Event{TenantID: a, ActorUserID: admin, Action: "privacy.consent.create", ResourceType: "consent_record", Outcome: "success"}
	if id, err := repo.RecordConsent(ctx, a, "consent-ci-unidentified", unidentified, consentEvent); id != "" || !errors.Is(err, common.ErrValidation) {
		t.Fatalf("unidentified consent accepted through repository: id=%q err=%v", id, err)
	}
	if err := pool.QueryRow(ctx, "SELECT count(*) FROM consent_records WHERE tenant_id=$1", a).Scan(&consentCount); err != nil || consentCount != 0 {
		t.Fatal("unidentified consent persisted")
	}
	var unidentifiedAudits int
	if err := pool.QueryRow(ctx, "SELECT count(*) FROM audit_logs WHERE tenant_id=$1 AND action='privacy.consent.create'", a).Scan(&unidentifiedAudits); err != nil || unidentifiedAudits != 0 {
		t.Fatal("unidentified consent produced success audit")
	}
	createRequest := privacyapp.CreateRequest{SubjectType: "user", SubjectID: &shared, RequestType: "export"}
	if id, err := svc.CreateRequest(ctx, a, admin, "request-ci", createRequest, badAudit); err == nil || id != "" {
		t.Fatal("request committed without audit")
	}
	var requestCount int
	if err := pool.QueryRow(ctx, "SELECT count(*) FROM data_subject_requests WHERE tenant_id=$1", a).Scan(&requestCount); err != nil || requestCount != 0 {
		t.Fatal("request not rolled back")
	}
	if _, err := svc.CreateRequest(ctx, c, admin, "request-ci", createRequest, goodAudit); !errors.Is(err, pgx.ErrNoRows) {
		t.Fatalf("unrelated tenant request: %v", err)
	}
	if _, err := svc.CreateRequest(ctx, a, shared, "request-ci", createRequest, goodAudit); !errors.Is(err, common.ErrValidation) {
		t.Fatalf("mismatched audit identity: %v", err)
	}
	createdRequest, err := svc.CreateRequest(ctx, a, admin, "request-ci", createRequest, goodAudit)
	if err != nil {
		t.Fatal(err)
	}
	var requestAudits int
	if err := pool.QueryRow(ctx, "SELECT count(*) FROM audit_logs WHERE tenant_id=$1 AND resource_id=$2 AND actor_user_id=$3 AND action='privacy.request.create'", a, createdRequest, admin).Scan(&requestAudits); err != nil || requestAudits != 1 {
		t.Fatal("request audit missing or duplicated")
	}
	email := "unlinked@example.invalid"
	if _, err := svc.CreateRequest(ctx, b, admin, "request-ci-email", privacyapp.CreateRequest{SubjectType: "customer", RequesterEmail: &email, RequestType: "export"}, goodAudit); err != nil {
		t.Fatalf("unlinked email request: %v", err)
	}
	if _, err := svc.RecordConsent(ctx, c, "consent-ci", consent, goodAudit); !errors.Is(err, pgx.ErrNoRows) {
		t.Fatalf("unrelated tenant consent: %v", err)
	}
	consentID, err := svc.RecordConsent(ctx, a, "consent-ci", consent, goodAudit)
	if err != nil {
		t.Fatal(err)
	}
	if err := svc.RevokeConsent(ctx, a, consentID, badAudit); err == nil {
		t.Fatal("consent revoked despite failed audit")
	}
	var revoked bool
	if err := pool.QueryRow(ctx, "SELECT withdrawn_at IS NOT NULL FROM consent_records WHERE tenant_id=$1 AND id=$2", a, consentID).Scan(&revoked); err != nil || revoked {
		t.Fatal("consent revocation not rolled back")
	}
	if err := svc.RevokeConsent(ctx, b, consentID, goodAudit); !errors.Is(err, pgx.ErrNoRows) {
		t.Fatalf("cross-tenant consent revoke: %v", err)
	}
	if err := svc.RevokeConsent(ctx, a, consentID, goodAudit); err != nil {
		t.Fatal(err)
	}
	if err := pool.QueryRow(ctx, "SELECT withdrawn_at IS NOT NULL FROM consent_records WHERE tenant_id=$1 AND id=$2", a, consentID).Scan(&revoked); err != nil || !revoked {
		t.Fatal("authorized consent revocation did not commit")
	}
	var creates, revokes int
	if err := pool.QueryRow(ctx, "SELECT count(*) FILTER (WHERE action='privacy.consent.create'), count(*) FILTER (WHERE action='privacy.consent.revoke') FROM audit_logs WHERE tenant_id=$1 AND resource_id=$2 AND actor_user_id=$3", a, consentID, admin).Scan(&creates, &revokes); err != nil || creates != 1 || revokes != 1 {
		t.Fatalf("consent audit counts create=%d revoke=%d err=%v", creates, revokes, err)
	}
	requestEvent := func(tenant, subject, kind, action string) audit.Event {
		t.Helper()
		ev := event(tenant, action)
		if err := pool.QueryRow(ctx, `
			INSERT INTO data_subject_requests(tenant_id,subject_type,subject_id,request_type,status,created_by_user_id)
			VALUES ($1,'user',$2,$3,'in_progress',$4) RETURNING id::text
		`, tenant, subject, kind, admin).Scan(&ev.ResourceID); err != nil {
			t.Fatal(err)
		}
		return ev
	}
	assertRequest := func(tenant string, ev audit.Event, want string) {
		t.Helper()
		got, err := repo.GetRequest(ctx, tenant, ev.ResourceID)
		if err != nil || got.Status != want {
			t.Fatalf("request status=%s want=%s err=%v", got.Status, want, err)
		}
		if want == "completed" && got.ResolvedAt == nil {
			t.Fatal("completed request has no resolution timestamp")
		}
	}
	blockEvent := requestEvent(a, shared, "blocking", "privacy.subject.block")
	if data, err := svc.ExportSubjectData(ctx, a, createdRequest, goodAudit); !errors.Is(err, common.ErrConflict) || data != nil {
		t.Fatalf("open request authorized export: %v", err)
	}
	if data, err := svc.ExportSubjectData(ctx, a, blockEvent.ResourceID, goodAudit); !errors.Is(err, common.ErrConflict) || data != nil {
		t.Fatalf("blocking request authorized export: %v", err)
	}
	// Wrong request type, wrong subject and wrong tenant cannot authorize a mutation.
	wrongKind := requestEvent(a, shared, "export", "privacy.subject.block")
	if err := repo.BlockSubject(ctx, a, "user", shared, wrongKind); !errors.Is(err, common.ErrConflict) {
		t.Fatalf("wrong request kind: %v", err)
	}
	if err := repo.BlockSubject(ctx, a, "user", exclusive, blockEvent); !errors.Is(err, pgx.ErrNoRows) {
		t.Fatalf("wrong subject: %v", err)
	}
	cancelEvent := requestEvent(a, shared, "blocking", "privacy.subject.block")
	cancelTx, err := pool.Begin(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer cancelTx.Rollback(context.Background())
	if _, err := cancelTx.Exec(ctx, "UPDATE data_subject_requests SET status='cancelled' WHERE tenant_id=$1 AND id=$2", a, cancelEvent.ResourceID); err != nil {
		t.Fatal(err)
	}
	cancelled := make(chan error, 1)
	go func() {
		cancelled <- repo.BlockSubject(ctx, a, "user", shared, cancelEvent)
	}()
	select {
	case err := <-cancelled:
		t.Fatalf("block returned before cancellation committed: %v", err)
	case <-time.After(150 * time.Millisecond):
	}
	if err := cancelTx.Commit(ctx); err != nil {
		t.Fatal(err)
	}
	select {
	case err := <-cancelled:
		if !errors.Is(err, common.ErrConflict) {
			t.Fatalf("cancelled request authorized block: %v", err)
		}
	case <-ctx.Done():
		t.Fatal("blocked request did not resume")
	}
	assertRequest(a, cancelEvent, "cancelled")
	if active, err := auth.UserHasTenant(ctx, shared, a); err != nil || !active {
		t.Fatal("invalid request modified membership")
	}
	// The fixture owns its tenants. Cash opening must serialize with
	// privacy and team deactivation, including an already in-flight opening.
	cashRepo := salesinfra.NewCashRepo(pool)
	cashSvc := salesapp.NewCashService(db.NewPgxUnitOfWork(pool), cashRepo, nil, audit.New(pool, slog.Default()), validator.New(), slog.Default())
	teamSvc := team.New(pool, audit.New(pool, slog.Default()))
	register, err := cashRepo.EnsureDefaultRegister(ctx, a)
	if err != nil {
		t.Fatal(err)
	}
	opening, err := pool.Begin(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer opening.Rollback(context.Background())
	session, err := cashRepo.OpenSession(ctx, opening, a, register, shared, platform.NewMoneyCents(0), nil)
	if err != nil {
		t.Fatal(err)
	}
	blocked := make(chan error, 1)
	go func() {
		blocked <- repo.BlockSubject(ctx, a, "user", shared, blockEvent)
	}()
	select {
	case err := <-blocked:
		t.Fatalf("deactivation returned before opening committed: %v", err)
	case <-time.After(150 * time.Millisecond):
	}
	if err := opening.Commit(ctx); err != nil {
		t.Fatal(err)
	}
	select {
	case err := <-blocked:
		if !errors.Is(err, common.ErrConflict) {
			t.Fatalf("open cash must block privacy deactivation: %v", err)
		}
	case <-ctx.Done():
		t.Fatal("deactivation did not resume")
	}
	disabled := false
	if err := teamSvc.UpdateMember(ctx, a, admin, shared, "", &disabled, "", "", ""); !errors.Is(err, common.ErrConflict) {
		t.Fatalf("open cash must block team deactivation: %v", err)
	}
	if active, err := auth.UserHasTenant(ctx, shared, a); err != nil || !active {
		t.Fatal("guard modified membership")
	}
	if _, err := cashSvc.CloseSession(ctx, a, admin, session, salesapp.CashCloseRequest{ClosingAmount: platform.NewMoneyCents(0)}); err != nil {
		t.Fatal(err)
	}
	// Invalid inet input makes the real audit INSERT fail. The membership
	// update must roll back with it, not merely log an error after commit.
	assertRequest(a, blockEvent, "in_progress")
	failingEvent := blockEvent
	failingEvent.IP = "invalid-inet-ci"
	if err := repo.BlockSubject(ctx, a, "user", shared, failingEvent); err == nil {
		t.Fatal("block committed without audit")
	}
	if active, err := auth.UserHasTenant(ctx, shared, a); err != nil || !active {
		t.Fatal("audit failure did not roll back membership update")
	}
	if err := repo.BlockSubject(ctx, c, "user", shared, event(c, "privacy.subject.block")); !errors.Is(err, pgx.ErrNoRows) {
		t.Fatalf("unrelated tenant block: %v", err)
	}
	assertRequest(a, blockEvent, "in_progress")
	if err := repo.BlockSubject(ctx, a, "user", shared, blockEvent); err != nil {
		t.Fatal(err)
	}
	assertRequest(a, blockEvent, "completed")
	if err := repo.BlockSubject(ctx, a, "user", shared, blockEvent); !errors.Is(err, common.ErrConflict) {
		t.Fatalf("completed request replay: %v", err)
	}
	// Opposite order: after deactivation commits, a stale authenticated
	// caller may not open a new session in that company.
	if _, err := cashSvc.OpenSession(ctx, a, shared, salesapp.CashOpenRequest{}); !errors.Is(err, common.ErrForbidden) {
		t.Fatalf("inactive membership opened cash: %v", err)
	}
	for tenant, want := range map[string]bool{a: false, b: true} {
		ok, err := auth.UserHasTenant(ctx, shared, tenant)
		if err != nil || ok != want {
			t.Fatalf("membership active=%v want=%v err=%v", ok, want, err)
		}
		var exportRequest string
		if err := pool.QueryRow(ctx, "INSERT INTO data_subject_requests(tenant_id,subject_type,subject_id,request_type,status) VALUES ($1,'user',$2,'export','in_progress') RETURNING id::text", tenant, shared).Scan(&exportRequest); err != nil {
			t.Fatal(err)
		}
		exportEvent := event(tenant, "privacy.subject.export")
		exportEvent.ResourceID = exportRequest
		exportEvent.IP = "invalid-inet-ci"
		if data, err := repo.ExportSubjectData(ctx, tenant, "user", shared, exportEvent); err == nil || data != nil {
			t.Fatal("export released data despite failed audit")
		}
		exportEvent.IP = ""
		data, err := repo.ExportSubjectData(ctx, tenant, "user", shared, exportEvent)
		var committed int
		if err := pool.QueryRow(ctx, "SELECT count(*) FROM audit_logs WHERE tenant_id=$1 AND resource_id=$2 AND action='privacy.subject.export'", tenant, exportRequest).Scan(&committed); err != nil || committed != 1 {
			t.Fatal("export audit not committed exactly once")
		}
		if err != nil || data["active"] != want {
			t.Fatalf("scoped export active: %v", err)
		}
		if login, ok := data["last_login_at"].(*string); !ok || login != nil {
			t.Fatal("global last login leaked from a shared identity")
		}
	}
	// Even an inactive second membership blocks global anonymization.
	if err := repo.AnonymizeSubject(ctx, b, "user", shared, requestEvent(b, shared, "anonymization", "privacy.subject.anonymize")); !errors.Is(err, common.ErrConflict) {
		t.Fatalf("shared anonymization: %v", err)
	}
	u, err := auth.GetByID(ctx, shared)
	if err != nil || !u.Active || u.Name != "Privacy fixture" {
		t.Fatal("shared identity changed globally")
	}
	if err := repo.BlockSubject(ctx, a, "user", admin, requestEvent(a, admin, "blocking", "privacy.subject.block")); !errors.Is(err, common.ErrForbidden) {
		t.Fatalf("admin block: %v", err)
	}
	if err := repo.AnonymizeSubject(ctx, a, "user", admin, requestEvent(a, admin, "anonymization", "privacy.subject.anonymize")); !errors.Is(err, common.ErrForbidden) {
		t.Fatalf("admin anonymization: %v", err)
	}
	before, err := auth.GetByID(ctx, exclusive)
	if err != nil {
		t.Fatal(err)
	}
	anonymizeEvent := requestEvent(a, exclusive, "deletion", "privacy.subject.anonymize")
	badAnonymize := anonymizeEvent
	badAnonymize.IP = "invalid-inet-ci"
	if err := repo.AnonymizeSubject(ctx, a, "user", exclusive, badAnonymize); err == nil {
		t.Fatal("anonymization committed despite audit failure")
	}
	assertRequest(a, anonymizeEvent, "in_progress")
	if unchanged, err := auth.GetByID(ctx, exclusive); err != nil || unchanged.AuthVersion != before.AuthVersion || !unchanged.Active || unchanged.Name != before.Name {
		t.Fatal("failed anonymization changed identity")
	}
	if err := repo.AnonymizeSubject(ctx, a, "user", exclusive, anonymizeEvent); err != nil {
		t.Fatal(err)
	}
	assertRequest(a, anonymizeEvent, "completed")
	after, err := auth.GetByID(ctx, exclusive)
	if err != nil || after.Active || after.Name != "Usuario anonimizado" || after.AuthVersion != before.AuthVersion+1 {
		t.Fatal("exclusive identity not safely anonymized")
	}
	ok, err := auth.UserHasTenant(ctx, exclusive, a)
	if err != nil || ok {
		t.Fatal("exclusive membership still active")
	}
	var count int
	if err := pool.QueryRow(ctx, "SELECT count(*) FROM audit_logs WHERE tenant_id=$1 AND action IN ('privacy.subject.block','privacy.subject.anonymize') AND actor_user_id=$2", a, admin).Scan(&count); err != nil || count != 2 {
		t.Fatalf("expected exactly two successful audited user mutations, got %d err=%v", count, err)
	}
	var request string
	if err := pool.QueryRow(ctx, "INSERT INTO data_subject_requests(tenant_id,subject_type,subject_id,request_type) VALUES ($1,'user',$2,'blocking') RETURNING id::text", a, shared).Scan(&request); err != nil {
		t.Fatal(err)
	}
	statusEvent := event(a, "privacy.request.update")
	statusEvent.ResourceID = request
	statusEvent.IP = "invalid-inet-ci"
	if err := repo.UpdateRequestStatus(ctx, a, request, "open", "in_progress", nil, statusEvent); err == nil {
		t.Fatal("status committed without audit")
	}
	current, err := repo.GetRequest(ctx, a, request)
	if err != nil || current.Status != "open" {
		t.Fatal("audit failure did not roll back status")
	}
	statusEvent.IP = ""
	// shared is blocked in A but still active in B; historical attribution
	// must not authorize new request or consent mutations.
	inactiveAudit := audit.Event{ActorUserID: shared}
	inactiveStatus := statusEvent
	inactiveStatus.ActorUserID = shared
	if err := repo.UpdateRequestStatus(ctx, a, request, "open", "in_progress", nil, inactiveStatus); !errors.Is(err, common.ErrForbidden) {
		t.Fatalf("inactive actor status update: %v", err)
	}
	current, err = repo.GetRequest(ctx, a, request)
	if err != nil || current.Status != "open" {
		t.Fatal("inactive actor changed request status")
	}
	if id, err := svc.CreateRequest(ctx, a, shared, "inactive-actor-ci", createRequest, inactiveAudit); id != "" || !errors.Is(err, common.ErrForbidden) {
		t.Fatalf("inactive actor request creation: id=%q err=%v", id, err)
	}
	if id, err := svc.RecordConsent(ctx, a, "inactive-actor-ci", consent, inactiveAudit); id != "" || !errors.Is(err, common.ErrForbidden) {
		t.Fatalf("inactive actor consent creation: id=%q err=%v", id, err)
	}
	newConsent, err := svc.RecordConsent(ctx, a, "active-actor-ci", consent, goodAudit)
	if err != nil {
		t.Fatal(err)
	}
	if err := svc.RevokeConsent(ctx, a, newConsent, inactiveAudit); !errors.Is(err, common.ErrForbidden) {
		t.Fatalf("inactive actor consent revocation: %v", err)
	}
	if err := pool.QueryRow(ctx, "SELECT withdrawn_at IS NOT NULL FROM consent_records WHERE tenant_id=$1 AND id=$2", a, newConsent).Scan(&revoked); err != nil || revoked {
		t.Fatal("inactive actor withdrew consent")
	}
	if err := pool.QueryRow(ctx, "SELECT count(*) FROM audit_logs WHERE tenant_id=$1 AND actor_user_id=$2 AND action LIKE 'privacy.%'", a, shared).Scan(&count); err != nil || count != 0 {
		t.Fatalf("inactive actor committed privacy audit: count=%d err=%v", count, err)
	}
	if err := pool.QueryRow(ctx, "SELECT (SELECT count(*) FROM data_subject_requests WHERE tenant_id=$1 AND request_id='inactive-actor-ci') + (SELECT count(*) FROM consent_records WHERE tenant_id=$1 AND request_id='inactive-actor-ci')", a).Scan(&count); err != nil || count != 0 {
		t.Fatalf("inactive actor committed records: count=%d err=%v", count, err)
	}
	if err := svc.RevokeConsent(ctx, a, newConsent, goodAudit); err != nil {
		t.Fatalf("active actor consent revoke: %v", err)
	}
	if err := repo.UpdateRequestStatus(ctx, a, request, "open", "in_progress", nil, statusEvent); err != nil {
		t.Fatal(err)
	}
	if err := repo.UpdateRequestStatus(ctx, a, request, "open", "cancelled", nil, statusEvent); !errors.Is(err, common.ErrConflict) {
		t.Fatalf("stale status transition accepted: %v", err)
	}
	if err := pool.QueryRow(ctx, "SELECT count(*) FROM audit_logs WHERE tenant_id=$1 AND resource_id=$2 AND action='privacy.request.update'", a, request).Scan(&count); err != nil || count != 1 {
		t.Fatalf("expected one committed status audit, got %d err=%v", count, err)
	}

	t.Run("concurrent membership revocation fences all four mutations", func(t *testing.T) {
		if os.Getenv("GITHUB_ACTIONS") != "true" || os.Getenv("RUNNER_ENVIRONMENT") != "github-hosted" {
			t.Skip("requires hosted disposable integration database")
		}
		cfg, err := pgxpool.ParseConfig(dsn)
		if err != nil || cfg.ConnConfig.Host != "localhost" || cfg.ConnConfig.Port != 5433 || cfg.ConnConfig.Database != "sistemaemgo" {
			t.Fatal("unexpected integration database configuration")
		}
		cfg.MaxConns = 1
		appName := "privacy-fence-" + uuid.NewString()
		cfg.ConnConfig.RuntimeParams["application_name"] = appName
		worker, err := pgxpool.NewWithConfig(ctx, cfg)
		if err != nil {
			t.Fatal(err)
		}
		defer worker.Close()
		concurrentRepo := privacyinfra.NewRepo(worker)
		concurrentSvc := privacyapp.NewService(concurrentRepo)
		freshConsent, err := svc.RecordConsent(ctx, a, "concurrency-setup", consent, goodAudit)
		if err != nil {
			t.Fatal(err)
		}
		snapshot := func() [3]int {
			t.Helper()
			var n [3]int
			err := pool.QueryRow(ctx, "SELECT (SELECT count(*) FROM data_subject_requests WHERE tenant_id=$1), (SELECT count(*) FROM consent_records WHERE tenant_id=$1), (SELECT count(*) FROM audit_logs WHERE tenant_id=$1)", a).Scan(&n[0], &n[1], &n[2])
			if err != nil {
				t.Fatal(err)
			}
			return n
		}
		before := snapshot()
		cases := []struct {
			name string
			call func(context.Context) error
		}{
			{"request_create", func(run context.Context) error {
				_, err := concurrentSvc.CreateRequest(run, a, admin, "revocation-race", createRequest, goodAudit)
				return err
			}},
			{"request_status", func(run context.Context) error {
				return concurrentRepo.UpdateRequestStatus(run, a, request, "in_progress", "cancelled", nil, statusEvent)
			}},
			{"consent_create", func(run context.Context) error {
				_, err := concurrentSvc.RecordConsent(run, a, "revocation-race", consent, goodAudit)
				return err
			}},
			{"consent_revoke", func(run context.Context) error {
				return concurrentSvc.RevokeConsent(run, a, freshConsent, goodAudit)
			}},
		}
		for _, tc := range cases {
			t.Run(tc.name, func(t *testing.T) {
				run, stop := context.WithTimeout(ctx, 5*time.Second)
				defer stop()
				if _, err := pool.Exec(run, "UPDATE user_tenants SET active=true WHERE tenant_id=$1 AND user_id=$2", a, admin); err != nil {
					t.Fatal(err)
				}
				blocker, err := pool.Begin(run)
				if err != nil {
					t.Fatal(err)
				}
				defer blocker.Rollback(context.Background())
				var pid int32
				if err := blocker.QueryRow(run, "SELECT pg_backend_pid()").Scan(&pid); err != nil {
					t.Fatal(err)
				}
				if _, err := blocker.Exec(run, "UPDATE user_tenants SET active=false WHERE tenant_id=$1 AND user_id=$2", a, admin); err != nil {
					t.Fatal(err)
				}
				result := make(chan error, 1)
				go func() { result <- tc.call(run) }()
				// Observe the actual blocking backend, not a fixed sleep or
				// a timing assumption about when the worker reached its guard.
				for {
					var blocked bool
					if err := pool.QueryRow(run, "SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE application_name=$1 AND $2=ANY(pg_blocking_pids(pid)))", appName, pid).Scan(&blocked); err != nil {
						t.Fatal(err)
					}
					if blocked {
						break
					}
					select {
					case err := <-result:
						t.Fatalf("mutation escaped revocation lock: %v", err)
					case <-run.Done():
						t.Fatal("revocation blocker was not observed")
					case <-time.After(10 * time.Millisecond):
					}
				}
				if err := blocker.Commit(run); err != nil {
					t.Fatal(err)
				}
				select {
				case err := <-result:
					if !errors.Is(err, common.ErrForbidden) {
						t.Fatalf("revoked actor mutation: %v", err)
					}
				case <-run.Done():
					t.Fatal("mutation did not finish after revocation")
				}
				if got := snapshot(); got != before {
					t.Fatalf("refused operation changed record/audit counts: got %v want %v", got, before)
				}
				current, err := repo.GetRequest(run, a, request)
				if err != nil || current.Status != "in_progress" {
					t.Fatal("refused operation changed request")
				}
				var withdrawn bool
				if err := pool.QueryRow(run, "SELECT withdrawn_at IS NOT NULL FROM consent_records WHERE tenant_id=$1 AND id=$2", a, freshConsent).Scan(&withdrawn); err != nil || withdrawn {
					t.Fatal("refused operation withdrew consent")
				}
			})
		}
		// In the opposite order, hold the audit table in the disposable
		// database to pause each operation after its actor guard. Observe
		// both blocking edges before allowing the operation to commit.
		for i, tc := range cases {
			t.Run(tc.name+"_mutation_first", func(t *testing.T) {
				run, stop := context.WithTimeout(ctx, 5*time.Second)
				defer stop()
				if _, err := pool.Exec(run, "UPDATE user_tenants SET active=true WHERE tenant_id=$1 AND user_id=$2", a, admin); err != nil {
					t.Fatal(err)
				}
				before := snapshot()
				gate, err := pool.Begin(run)
				if err != nil {
					t.Fatal(err)
				}
				defer gate.Rollback(context.Background())
				var gatePID int32
				if err := gate.QueryRow(run, "SELECT pg_backend_pid()").Scan(&gatePID); err != nil {
					t.Fatal(err)
				}
				if _, err := gate.Exec(run, "LOCK TABLE audit_logs IN SHARE MODE"); err != nil {
					t.Fatal(err)
				}
				mutation := make(chan error, 1)
				go func() { mutation <- tc.call(run) }()
				var workerPID int32
				for {
					err := pool.QueryRow(run, "SELECT pid FROM pg_stat_activity WHERE application_name=$1 AND $2=ANY(pg_blocking_pids(pid))", appName, gatePID).Scan(&workerPID)
					if err == nil {
						break
					}
					if !errors.Is(err, pgx.ErrNoRows) {
						t.Fatal(err)
					}
					select {
					case err := <-mutation:
						t.Fatalf("mutation escaped audit gate: %v", err)
					case <-run.Done():
						t.Fatal("audit gate was not observed")
					case <-time.After(10 * time.Millisecond):
					}
				}
				revocation := make(chan error, 1)
				revokerPID := make(chan int32, 1)
				go func() {
					tx, err := pool.Begin(run)
					if err != nil {
						revocation <- err
						return
					}
					defer tx.Rollback(context.Background())
					var pid int32
					if err := tx.QueryRow(run, "SELECT pg_backend_pid()").Scan(&pid); err != nil {
						revocation <- err
						return
					}
					revokerPID <- pid
					if _, err := tx.Exec(run, "UPDATE user_tenants SET active=false WHERE tenant_id=$1 AND user_id=$2", a, admin); err != nil {
						revocation <- err
						return
					}
					revocation <- tx.Commit(run)
				}()
				var pid int32
				select {
				case pid = <-revokerPID:
				case err := <-revocation:
					t.Fatalf("revocation failed to start: %v", err)
				case <-run.Done():
					t.Fatal("revocation did not start")
				}
				for {
					var blocked bool
					if err := pool.QueryRow(run, "SELECT $1::int=ANY(pg_blocking_pids($2::int))", workerPID, pid).Scan(&blocked); err != nil {
						t.Fatal(err)
					}
					if blocked {
						break
					}
					select {
					case err := <-revocation:
						t.Fatalf("revocation escaped actor guard: %v", err)
					case <-run.Done():
						t.Fatal("actor lock was not observed")
					case <-time.After(10 * time.Millisecond):
					}
				}
				if err := gate.Commit(run); err != nil {
					t.Fatal(err)
				}
				for _, result := range []chan error{mutation, revocation} {
					select {
					case err := <-result:
						if err != nil {
							t.Fatal(err)
						}
					case <-run.Done():
						t.Fatal("serialized operations did not finish")
					}
				}
				want := before
				want[2]++
				if i == 0 {
					want[0]++
				}
				if i == 2 {
					want[1]++
				}
				if got := snapshot(); got != want {
					t.Fatalf("serialized mutation counts: got %v want %v", got, want)
				}
				var active bool
				if err := pool.QueryRow(run, "SELECT active FROM user_tenants WHERE tenant_id=$1 AND user_id=$2", a, admin).Scan(&active); err != nil || active {
					t.Fatal("revocation did not commit")
				}
				if i == 1 {
					current, err := repo.GetRequest(run, a, request)
					if err != nil || current.Status != "cancelled" {
						t.Fatal("authorized status mutation did not commit")
					}
				}
				if i == 3 {
					var withdrawn bool
					if err := pool.QueryRow(run, "SELECT withdrawn_at IS NOT NULL FROM consent_records WHERE tenant_id=$1 AND id=$2", a, freshConsent).Scan(&withdrawn); err != nil || !withdrawn {
						t.Fatal("authorized consent withdrawal did not commit")
					}
				}
			})
		}
		// Restore only the synthetic actor created by this test.
		if _, err := pool.Exec(ctx, "UPDATE user_tenants SET active=true WHERE tenant_id=$1 AND user_id=$2", a, admin); err != nil {
			t.Fatal(err)
		}
	})

}
