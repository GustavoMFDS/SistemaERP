package infrastructure

import (
	"context"
	"errors"
	"fmt"

	"github.com/example/sistemaemgo/internal/modules/audit"
	"github.com/example/sistemaemgo/internal/modules/common"
	privacyapp "github.com/example/sistemaemgo/internal/modules/privacy/application"
	privacy "github.com/example/sistemaemgo/internal/modules/privacy/domain"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"
	"github.com/jackc/pgx/v5/pgxpool"
)

type Repo struct {
	db *pgxpool.Pool
}

func NewRepo(dbpool *pgxpool.Pool) *Repo {
	return &Repo{db: dbpool}
}

func (r *Repo) CreateRequest(ctx context.Context, tenantID, actorUserID, requestID string, req privacyapp.CreateRequest, event audit.Event) (string, error) {
	if req.RequestType == "blocking" && req.SubjectType != "user" {
		return "", common.ErrValidation
	}
	if event.ActorUserID != actorUserID || actorUserID == "" || event.TenantID != tenantID ||
		event.ResourceType != "data_subject_request" || event.ResourceID != "" ||
		event.Action != "privacy.request.create" || event.Outcome != "success" {
		return "", common.ErrValidation
	}
	tx, err := r.db.Begin(ctx)
	if err != nil {
		return "", err
	}
	defer tx.Rollback(ctx)
	// The insert references the company. Lock it before the actor to
	// preserve the company -> membership order used by team administration.
	if err := lockPrivacyCompanyForInsert(ctx, tx, tenantID); err != nil {
		return "", err
	}
	if err := audit.RequireActiveActorTx(ctx, tx, tenantID, actorUserID); err != nil {
		return "", err
	}
	if req.SubjectID != nil {
		var scoped bool
		switch req.SubjectType {
		case "customer":
			err = tx.QueryRow(ctx, "SELECT EXISTS(SELECT 1 FROM customers WHERE tenant_id=$1 AND id=$2)", tenantID, *req.SubjectID).Scan(&scoped)
		case "user":
			err = tx.QueryRow(ctx, "SELECT EXISTS(SELECT 1 FROM user_tenants WHERE tenant_id=$1 AND user_id=$2)", tenantID, *req.SubjectID).Scan(&scoped)
		default:
			return "", common.ErrValidation
		}
		if err != nil {
			return "", err
		}
		if !scoped {
			return "", pgx.ErrNoRows
		}
	}
	var id string
	err = tx.QueryRow(ctx, `
		INSERT INTO data_subject_requests(
			tenant_id, subject_type, subject_id, requester_email, request_type,
			notes, created_by_user_id, request_id
		)
		VALUES ($1,$2,NULLIF($3, '')::uuid,$4,$5,$6,NULLIF($7, '')::uuid,$8)
		RETURNING id::text
	`, tenantID, req.SubjectType, strPtr(req.SubjectID), req.RequesterEmail, req.RequestType, req.Notes, actorUserID, requestID).Scan(&id)
	if err != nil {
		return "", err
	}
	event.ResourceID = id
	event.RequestID = requestID
	event.Metadata = nil
	if err := r.commitMutation(ctx, tx, tenantID, "privacy.request.create", event); err != nil {
		return "", err
	}
	return id, nil
}

func (r *Repo) ListRequests(ctx context.Context, tenantID string, limit, offset int) ([]privacy.DataSubjectRequest, error) {
	rows, err := r.db.Query(ctx, `
		SELECT id::text, tenant_id::text, subject_type, subject_id::text, requester_email::text,
		       request_type, status, notes, requested_at::text, resolved_at::text,
		       created_by_user_id::text, request_id
		FROM data_subject_requests
		WHERE tenant_id=$1
		ORDER BY requested_at DESC, id DESC
		LIMIT $2 OFFSET $3
	`, tenantID, limit, offset)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	return scanRequests(rows)
}

func (r *Repo) GetRequest(ctx context.Context, tenantID, id string) (privacy.DataSubjectRequest, error) {
	rows, err := r.db.Query(ctx, `
		SELECT id::text, tenant_id::text, subject_type, subject_id::text, requester_email::text,
		       request_type, status, notes, requested_at::text, resolved_at::text,
		       created_by_user_id::text, request_id
		FROM data_subject_requests
		WHERE tenant_id=$1 AND id=$2
	`, tenantID, id)
	if err != nil {
		return privacy.DataSubjectRequest{}, err
	}
	defer rows.Close()
	items, err := scanRequests(rows)
	if err != nil {
		return privacy.DataSubjectRequest{}, err
	}
	if len(items) == 0 {
		return privacy.DataSubjectRequest{}, pgx.ErrNoRows
	}
	return items[0], nil
}

func (r *Repo) UpdateRequestStatus(ctx context.Context, tenantID, id, previousStatus, status string, notes *string, event audit.Event) error {
	if event.TenantID != tenantID || event.Action != "privacy.request.update" || event.ActorUserID == "" ||
		event.ResourceType != "data_subject_request" || event.ResourceID != id || event.Outcome != "success" {
		return common.ErrValidation
	}
	tx, err := r.db.Begin(ctx)
	if err != nil {
		return err
	}
	defer tx.Rollback(ctx)
	tag, err := tx.Exec(ctx, `
		UPDATE data_subject_requests
		SET status=$3,
		    notes=COALESCE($4, notes),
		    resolved_at=CASE WHEN $3 IN ('completed', 'rejected', 'cancelled') THEN now() ELSE resolved_at END
		WHERE tenant_id=$1 AND id=$2 AND status=$5
	`, tenantID, id, status, notes, previousStatus)
	if err != nil {
		return err
	}
	if tag.RowsAffected() != 1 {
		var exists bool
		if err := tx.QueryRow(ctx, "SELECT EXISTS(SELECT 1 FROM data_subject_requests WHERE tenant_id=$1 AND id=$2)", tenantID, id).Scan(&exists); err != nil {
			return err
		}
		if !exists {
			return pgx.ErrNoRows
		}
		return common.ErrConflict
	}
	// UPDATE holds the request lock. Match subject actions' request -> actor
	// order; authorization refusal rolls back the uncommitted status change.
	if err := audit.RequireActiveActorTx(ctx, tx, tenantID, event.ActorUserID); err != nil {
		return err
	}
	return r.commitMutation(ctx, tx, tenantID, "privacy.request.update", event)
}

// Commit only when the required audit event is persisted in the same transaction.
func (r *Repo) commitMutation(ctx context.Context, tx pgx.Tx, tenantID, action string, event audit.Event) error {
	if event.TenantID != tenantID || event.Action != action || event.ActorUserID == "" ||
		event.ResourceType != "data_subject_request" || event.ResourceID == "" || event.Outcome != "success" {
		return common.ErrValidation
	}
	if err := audit.New(r.db, nil).RecordTx(ctx, tx, event); err != nil {
		return err
	}
	return tx.Commit(ctx)
}

// lockSubjectRequest binds the authorized operation to the persisted request.
// The row lock serializes cancellation/status changes with the action.
func lockSubjectRequest(ctx context.Context, tx pgx.Tx, tenantID, subjectType, subjectID, action string, event audit.Event) error {
	if event.TenantID != tenantID || event.Action != action || event.ActorUserID == "" ||
		event.ResourceType != "data_subject_request" || event.ResourceID == "" || event.Outcome != "success" {
		return common.ErrValidation
	}
	var kind, status string
	if err := tx.QueryRow(ctx, `
		SELECT request_type, status FROM data_subject_requests
		WHERE tenant_id=$1 AND id=$2 AND subject_type=$3 AND subject_id=$4
		FOR UPDATE
	`, tenantID, event.ResourceID, subjectType, subjectID).Scan(&kind, &status); err != nil {
		return err
	}
	if status != "in_progress" {
		return common.ErrConflict
	}
	switch action {
	case "privacy.subject.export":
		if kind != "export" {
			return common.ErrConflict
		}
	case "privacy.subject.anonymize":
		if kind != "anonymization" && kind != "deletion" {
			return common.ErrConflict
		}
	case "privacy.subject.block":
		if kind != "blocking" || subjectType != "user" {
			return common.ErrConflict
		}
	default:
		return common.ErrValidation
	}
	return audit.RequireActiveActorTx(ctx, tx, tenantID, event.ActorUserID)
}

// Completion, subject mutation and its success audit are one transaction.
func (r *Repo) completeSubjectRequest(ctx context.Context, tx pgx.Tx, tenantID, action string, event audit.Event) error {
	tag, err := tx.Exec(ctx, `
		UPDATE data_subject_requests SET status='completed', resolved_at=now()
		WHERE tenant_id=$1 AND id=$2 AND status='in_progress'
	`, tenantID, event.ResourceID)
	if err != nil {
		return err
	}
	if tag.RowsAffected() != 1 {
		return common.ErrConflict
	}
	return r.commitMutation(ctx, tx, tenantID, action, event)
}

// A repeatable-read snapshot may lose a race against a committed request
// update or actor revocation. Do not automatically replay an audited export.
func exportConflict(err error) error {
	var pgErr *pgconn.PgError
	if errors.As(err, &pgErr) && pgErr.Code == "40001" {
		return common.ErrConflict
	}
	return err
}

func (r *Repo) ExportSubjectData(ctx context.Context, tenantID, subjectType, subjectID string, event audit.Event) (map[string]any, error) {
	if event.TenantID != tenantID || event.Action != "privacy.subject.export" ||
		event.ActorUserID == "" || event.ResourceType != "data_subject_request" ||
		event.ResourceID == "" || event.Outcome != "success" {
		return nil, common.ErrValidation
	}
	tx, err := r.db.BeginTx(ctx, pgx.TxOptions{IsoLevel: pgx.RepeatableRead})
	if err != nil {
		return nil, exportConflict(err)
	}
	defer tx.Rollback(ctx)
	// Keep the request and active actor locked until the audited snapshot commits.
	if err := lockSubjectRequest(ctx, tx, tenantID, subjectType, subjectID, "privacy.subject.export", event); err != nil {
		return nil, exportConflict(err)
	}
	var data map[string]any
	switch subjectType {
	case "customer":
		data, err = r.exportCustomer(ctx, tx, tenantID, subjectID)
	case "user":
		data, err = r.exportUser(ctx, tx, tenantID, subjectID)
	default:
		return nil, fmt.Errorf("unsupported subject type")
	}
	if err != nil {
		return nil, exportConflict(err)
	}
	if err := audit.New(r.db, nil).RecordTx(ctx, tx, event); err != nil {
		return nil, exportConflict(err)
	}
	if err := tx.Commit(ctx); err != nil {
		return nil, exportConflict(err)
	}
	return data, nil
}

func (r *Repo) AnonymizeSubject(ctx context.Context, tenantID, subjectType, subjectID string, event audit.Event) error {
	switch subjectType {
	case "customer":
		tx, err := r.db.Begin(ctx)
		if err != nil {
			return err
		}
		defer tx.Rollback(ctx)
		if err := lockSubjectRequest(ctx, tx, tenantID, subjectType, subjectID, "privacy.subject.anonymize", event); err != nil {
			return err
		}
		tag, err := tx.Exec(ctx, `
			UPDATE customers
			SET name='Titular anonimizado', document=NULL, email=NULL, phone=NULL, updated_at=now()
			WHERE tenant_id=$1 AND id=$2
		`, tenantID, subjectID)
		if err != nil {
			return err
		}
		if tag.RowsAffected() == 0 {
			return pgx.ErrNoRows
		}
		return r.completeSubjectRequest(ctx, tx, tenantID, "privacy.subject.anonymize", event)
	case "user":
		return r.mutateUserSubject(ctx, tenantID, subjectID, true, event)
	default:
		return fmt.Errorf("unsupported subject type")
	}
}

func (r *Repo) BlockSubject(ctx context.Context, tenantID, subjectType, subjectID string, event audit.Event) error {
	if subjectType != "user" {
		return common.ErrValidation
	}
	return r.mutateUserSubject(ctx, tenantID, subjectID, false, event)
}

// User identity is global, membership is tenant-local. A privacy action in
// one store must not disable or anonymize an identity used by another store.
func (r *Repo) mutateUserSubject(ctx context.Context, tenantID, subjectID string, anonymize bool, event audit.Event) error {
	tx, err := r.db.Begin(ctx)
	if err != nil {
		return err
	}
	defer tx.Rollback(ctx)
	// Same lock order as team administration: serialize changes in this tenant.
	var locked string
	if err := tx.QueryRow(ctx, "SELECT id::text FROM companies WHERE id=$1 FOR UPDATE", tenantID).Scan(&locked); err != nil {
		return err
	}
	action := "privacy.subject.block"
	if anonymize {
		action = "privacy.subject.anonymize"
	}
	if err := lockSubjectRequest(ctx, tx, tenantID, "user", subjectID, action, event); err != nil {
		return err
	}
	// Lock the user row before checking all memberships. New memberships
	// reference this row through a foreign key.
	if err := tx.QueryRow(ctx, `
		SELECT u.id::text FROM users u
		JOIN user_tenants ut ON ut.user_id=u.id
		WHERE ut.tenant_id=$1 AND u.id=$2 FOR UPDATE OF u, ut
	`, tenantID, subjectID).Scan(&locked); err != nil {
		return err
	}
	var administrator, shared bool
	if err := tx.QueryRow(ctx, `
		SELECT EXISTS (
			SELECT 1 FROM user_tenant_roles ur JOIN roles role ON role.id=ur.role_id
			WHERE ur.tenant_id=$1 AND ur.user_id=$2 AND role.name='admin'
		), EXISTS (
			SELECT 1 FROM user_tenants WHERE user_id=$2 AND tenant_id<>$1
		)
	`, tenantID, subjectID).Scan(&administrator, &shared); err != nil {
		return err
	}
	if administrator {
		// Follow the team module's controlled administrator provisioning policy.
		return common.ErrForbidden
	}
	if anonymize && shared {
		// Include inactive memberships: historical ownership is still shared.
		return common.ErrConflict
	}
	// The company lock also fences cash opening. Do not strand a session
	// whose operator is about to lose access in this company.
	var openCash bool
	if err := tx.QueryRow(ctx, "SELECT EXISTS(SELECT 1 FROM cash_sessions WHERE tenant_id=$1 AND opened_by_user_id=$2 AND status='open')", tenantID, subjectID).Scan(&openCash); err != nil {
		return err
	}
	if openCash {
		return common.ErrConflict
	}
	tag, err := tx.Exec(ctx, "UPDATE user_tenants SET active=false WHERE tenant_id=$1 AND user_id=$2", tenantID, subjectID)
	if err != nil {
		return err
	}
	if tag.RowsAffected() != 1 {
		return pgx.ErrNoRows
	}
	if anonymize {
		tag, err = tx.Exec(ctx, `
			UPDATE users
			SET name='Usuario anonimizado',
			    email=('anon+' || id::text || '@anonymized.local')::citext,
			    username=NULL, active=false, auth_version=auth_version+1,
			    updated_at=now()
			WHERE id=$1
		`, subjectID)
		if err != nil {
			return err
		}
		if tag.RowsAffected() != 1 {
			return pgx.ErrNoRows
		}
	}
	return r.completeSubjectRequest(ctx, tx, tenantID, action, event)
}

func (r *Repo) RecordConsent(ctx context.Context, tenantID, requestID string, req privacyapp.ConsentCreateRequest, event audit.Event) (string, error) {
	if req.SubjectID == nil || *req.SubjectID == "" {
		return "", common.ErrValidation
	}
	tx, err := r.db.Begin(ctx)
	if err != nil {
		return "", err
	}
	defer tx.Rollback(ctx)
	if err := lockPrivacyCompanyForInsert(ctx, tx, tenantID); err != nil {
		return "", err
	}
	if err := validateConsentActor(ctx, tx, tenantID, "privacy.consent.create", "", event); err != nil {
		return "", err
	}
	if req.SubjectID != nil {
		var scoped bool
		switch req.SubjectType {
		case "customer":
			err = tx.QueryRow(ctx, "SELECT EXISTS(SELECT 1 FROM customers WHERE tenant_id=$1 AND id=$2)", tenantID, *req.SubjectID).Scan(&scoped)
		case "user":
			err = tx.QueryRow(ctx, "SELECT EXISTS(SELECT 1 FROM user_tenants WHERE tenant_id=$1 AND user_id=$2)", tenantID, *req.SubjectID).Scan(&scoped)
		default:
			return "", common.ErrValidation
		}
		if err != nil {
			return "", err
		}
		if !scoped {
			return "", pgx.ErrNoRows
		}
	}
	var id string
	err = tx.QueryRow(ctx, `
		INSERT INTO consent_records(
			tenant_id, subject_type, subject_id, purpose, consent_text_version, source, request_id
		)
		VALUES ($1,$2,NULLIF($3, '')::uuid,$4,$5,$6,$7)
		RETURNING id::text
	`, tenantID, req.SubjectType, strPtr(req.SubjectID), req.Purpose, req.ConsentTextVersion, req.Source, requestID).Scan(&id)
	if err != nil {
		return "", err
	}
	event.ResourceID = id
	if err := audit.New(r.db, nil).RecordTx(ctx, tx, event); err != nil {
		return "", err
	}
	if err := tx.Commit(ctx); err != nil {
		return "", err
	}
	return id, nil
}

func validateConsentActor(ctx context.Context, tx pgx.Tx, tenantID, action, id string, event audit.Event) error {
	if event.TenantID != tenantID || event.Action != action || event.ActorUserID == "" ||
		event.ResourceType != "consent_record" || event.ResourceID != id || event.Outcome != "success" {
		return common.ErrValidation
	}
	return audit.RequireActiveActorTx(ctx, tx, tenantID, event.ActorUserID)
}

// Inserts acquire a company FK lock. Take that lock before the actor,
// avoiding inversion with team operations that lock company then membership.
func lockPrivacyCompanyForInsert(ctx context.Context, tx pgx.Tx, tenantID string) error {
	var id string
	return tx.QueryRow(ctx, "SELECT id::text FROM companies WHERE id=$1 FOR KEY SHARE", tenantID).Scan(&id)
}

func (r *Repo) ListConsents(ctx context.Context, tenantID string, limit, offset int) ([]privacy.ConsentRecord, error) {
	rows, err := r.db.Query(ctx, `
		SELECT id::text, tenant_id::text, subject_type, subject_id::text, purpose,
		       consent_text_version, consented_at::text, source, withdrawn_at::text, request_id
		FROM consent_records
		WHERE tenant_id=$1
		ORDER BY consented_at DESC, id DESC
		LIMIT $2 OFFSET $3
	`, tenantID, limit, offset)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	var items []privacy.ConsentRecord
	for rows.Next() {
		var item privacy.ConsentRecord
		if err := rows.Scan(&item.ID, &item.TenantID, &item.SubjectType, &item.SubjectID, &item.Purpose, &item.ConsentTextVersion, &item.ConsentedAt, &item.Source, &item.WithdrawnAt, &item.RequestID); err != nil {
			return nil, err
		}
		items = append(items, item)
	}
	return items, rows.Err()
}

func (r *Repo) RevokeConsent(ctx context.Context, tenantID, id string, event audit.Event) error {
	tx, err := r.db.Begin(ctx)
	if err != nil {
		return err
	}
	defer tx.Rollback(ctx)
	if err := validateConsentActor(ctx, tx, tenantID, "privacy.consent.revoke", id, event); err != nil {
		return err
	}
	tag, err := tx.Exec(ctx, `UPDATE consent_records SET withdrawn_at=COALESCE(withdrawn_at, now()) WHERE tenant_id=$1 AND id=$2`, tenantID, id)
	if err != nil {
		return err
	}
	if tag.RowsAffected() == 0 {
		return pgx.ErrNoRows
	}
	if err := audit.New(r.db, nil).RecordTx(ctx, tx, event); err != nil {
		return err
	}
	return tx.Commit(ctx)
}

func (r *Repo) exportCustomer(ctx context.Context, tx pgx.Tx, tenantID, subjectID string) (map[string]any, error) {
	var id, name string
	var document, email, phone *string
	err := tx.QueryRow(ctx, `
		SELECT id::text, name, document, email::text, phone
		FROM customers
		WHERE tenant_id=$1 AND id=$2
	`, tenantID, subjectID).Scan(&id, &name, &document, &email, &phone)
	if err != nil {
		return nil, err
	}
	sales, err := r.customerSales(ctx, tx, tenantID, subjectID)
	if err != nil {
		return nil, err
	}
	requests, err := r.subjectRequests(ctx, tx, tenantID, "customer", subjectID)
	if err != nil {
		return nil, err
	}
	consents, err := r.subjectConsents(ctx, tx, tenantID, "customer", subjectID)
	if err != nil {
		return nil, err
	}
	return map[string]any{
		"subject_type": "customer",
		"id":           id,
		"name":         name,
		"document":     document,
		"email":        email,
		"phone":        phone,
		"sales":        sales,
		"requests":     requests,
		"consents":     consents,
	}, nil
}

func (r *Repo) exportUser(ctx context.Context, tx pgx.Tx, tenantID, subjectID string) (map[string]any, error) {
	var id, email, username, name string
	var active bool
	var lastLoginAt *string
	err := tx.QueryRow(ctx, `
		SELECT u.id::text, COALESCE(u.email::text,''), COALESCE(u.username::text,''), u.name, (u.active AND ut.active),
		       CASE WHEN NOT EXISTS (SELECT 1 FROM user_tenants other WHERE other.user_id=u.id AND other.tenant_id<>ut.tenant_id)
		            THEN u.last_login_at::text ELSE NULL END
		FROM users u
		JOIN user_tenants ut ON ut.user_id=u.id
		WHERE ut.tenant_id=$1 AND u.id=$2
	`, tenantID, subjectID).Scan(&id, &email, &username, &name, &active, &lastLoginAt)
	if err != nil {
		return nil, err
	}
	requests, err := r.subjectRequests(ctx, tx, tenantID, "user", subjectID)
	if err != nil {
		return nil, err
	}
	consents, err := r.subjectConsents(ctx, tx, tenantID, "user", subjectID)
	if err != nil {
		return nil, err
	}
	events, err := r.actorAuditEvents(ctx, tx, tenantID, subjectID)
	if err != nil {
		return nil, err
	}
	return map[string]any{
		"subject_type":  "user",
		"id":            id,
		"email":         email,
		"username":      username,
		"name":          name,
		"active":        active,
		"last_login_at": lastLoginAt,
		"requests":      requests,
		"consents":      consents,
		"audit_events":  events,
	}, nil
}

// Collect a bounded section without returning partial results on query, scan
// or iteration failure. The extra row distinguishes 200 from overflow.
func collectExportRows(rows pgx.Rows, queryErr error, scan func(pgx.Rows) (map[string]any, error)) ([]map[string]any, error) {
	if queryErr != nil {
		return nil, queryErr
	}
	defer rows.Close()
	var out []map[string]any
	for rows.Next() {
		item, err := scan(rows)
		if err != nil {
			return nil, err
		}
		out = append(out, item)
		if len(out) > 200 {
			return nil, privacyapp.ErrExportLimit
		}
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}
	return out, nil
}

func (r *Repo) customerSales(ctx context.Context, tx pgx.Tx, tenantID, subjectID string) ([]map[string]any, error) {
	rows, err := tx.Query(ctx, `
		SELECT s.id::text, s.status, s.total::text, s.finalized_at::text, i.id::text
		FROM sales s
		LEFT JOIN invoices i ON i.sale_id=s.id AND i.tenant_id=s.tenant_id
		WHERE s.tenant_id=$1 AND s.customer_id=$2
		ORDER BY s.finalized_at DESC
		LIMIT 201
	`, tenantID, subjectID)
	return collectExportRows(rows, err, func(rows pgx.Rows) (map[string]any, error) {
		var id, status, total string
		var finalizedAt, invoiceID *string
		if err := rows.Scan(&id, &status, &total, &finalizedAt, &invoiceID); err != nil {
			return nil, err
		}
		return map[string]any{"id": id, "status": status, "total": total, "finalized_at": finalizedAt, "invoice_id": invoiceID}, nil
	})
}

func (r *Repo) subjectRequests(ctx context.Context, tx pgx.Tx, tenantID, subjectType, subjectID string) ([]map[string]any, error) {
	rows, err := tx.Query(ctx, `
		SELECT id::text, request_type, status, requested_at::text, resolved_at::text
		FROM data_subject_requests
		WHERE tenant_id=$1 AND subject_type=$2 AND subject_id=$3
		ORDER BY requested_at DESC
		LIMIT 201
	`, tenantID, subjectType, subjectID)
	return collectExportRows(rows, err, func(rows pgx.Rows) (map[string]any, error) {
		var id, requestType, status, requestedAt string
		var resolvedAt *string
		if err := rows.Scan(&id, &requestType, &status, &requestedAt, &resolvedAt); err != nil {
			return nil, err
		}
		return map[string]any{"id": id, "request_type": requestType, "status": status, "requested_at": requestedAt, "resolved_at": resolvedAt}, nil
	})
}

func (r *Repo) subjectConsents(ctx context.Context, tx pgx.Tx, tenantID, subjectType, subjectID string) ([]map[string]any, error) {
	rows, err := tx.Query(ctx, `
		SELECT id::text, purpose, consent_text_version, consented_at::text, source, withdrawn_at::text
		FROM consent_records
		WHERE tenant_id=$1 AND subject_type=$2 AND subject_id=$3
		ORDER BY consented_at DESC
		LIMIT 201
	`, tenantID, subjectType, subjectID)
	return collectExportRows(rows, err, func(rows pgx.Rows) (map[string]any, error) {
		var id, purpose, version, consentedAt, source string
		var withdrawnAt *string
		if err := rows.Scan(&id, &purpose, &version, &consentedAt, &source, &withdrawnAt); err != nil {
			return nil, err
		}
		return map[string]any{"id": id, "purpose": purpose, "consent_text_version": version, "consented_at": consentedAt, "source": source, "withdrawn_at": withdrawnAt}, nil
	})
}

func (r *Repo) actorAuditEvents(ctx context.Context, tx pgx.Tx, tenantID, subjectID string) ([]map[string]any, error) {
	rows, err := tx.Query(ctx, `
		SELECT id::text, action, resource_type, resource_id::text, request_id, created_at::text
		FROM audit_logs
		WHERE tenant_id=$1 AND actor_user_id=$2
		ORDER BY created_at DESC
		LIMIT 201
	`, tenantID, subjectID)
	return collectExportRows(rows, err, func(rows pgx.Rows) (map[string]any, error) {
		var id, action, resourceType, createdAt string
		var resourceID, requestID *string
		if err := rows.Scan(&id, &action, &resourceType, &resourceID, &requestID, &createdAt); err != nil {
			return nil, err
		}
		return map[string]any{"id": id, "action": action, "resource_type": resourceType, "resource_id": resourceID, "request_id": requestID, "created_at": createdAt}, nil
	})
}

func scanRequests(rows pgx.Rows) ([]privacy.DataSubjectRequest, error) {
	var items []privacy.DataSubjectRequest
	for rows.Next() {
		var item privacy.DataSubjectRequest
		if err := rows.Scan(&item.ID, &item.TenantID, &item.SubjectType, &item.SubjectID, &item.RequesterEmail, &item.RequestType, &item.Status, &item.Notes, &item.RequestedAt, &item.ResolvedAt, &item.CreatedByUserID, &item.RequestID); err != nil {
			return nil, err
		}
		items = append(items, item)
	}
	return items, rows.Err()
}

func strPtr(v *string) string {
	if v == nil {
		return ""
	}
	return *v
}
