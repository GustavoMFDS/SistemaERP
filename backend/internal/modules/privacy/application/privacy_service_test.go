package application

import (
	"context"
	"testing"

	"github.com/example/sistemaemgo/internal/modules/audit"
	"github.com/example/sistemaemgo/internal/modules/common"
	privacy "github.com/example/sistemaemgo/internal/modules/privacy/domain"
)

func TestCreateRequestValidatesAndUsesTenantContext(t *testing.T) {
	repo := &fakePrivacyRepo{}
	svc := NewService(repo)
	subjectID := "11111111-1111-1111-1111-111111111111"
	id, err := svc.CreateRequest(context.Background(), "tenant-1", "actor-1", "req-1", CreateRequest{
		SubjectType: "customer",
		SubjectID:   &subjectID,
		RequestType: "export",
	}, audit.Event{ActorUserID: "actor-1"})
	if err != nil {
		t.Fatalf("CreateRequest returned error: %v", err)
	}
	if id == "" || repo.createdTenant != "tenant-1" {
		t.Fatalf("expected tenant-scoped create, id=%q tenant=%q", id, repo.createdTenant)
	}
}

func TestCreateRequestRejectsInvalidInput(t *testing.T) {
	svc := NewService(&fakePrivacyRepo{})
	_, err := svc.CreateRequest(context.Background(), "tenant-1", "actor-1", "req-1", CreateRequest{
		SubjectType: "customer",
		RequestType: "export",
	}, audit.Event{ActorUserID: "actor-1"})
	if err != common.ErrValidation {
		t.Fatalf("expected validation error, got %v", err)
	}
}

func TestExportAndAnonymizeUseStoredRequestSubject(t *testing.T) {
	subjectID := "11111111-1111-1111-1111-111111111111"
	repo := &fakePrivacyRepo{request: privacy.DataSubjectRequest{ID: "22222222-2222-2222-2222-222222222222", TenantID: "tenant-1", SubjectType: "customer", SubjectID: &subjectID}}
	svc := NewService(repo)

	data, err := svc.ExportSubjectData(context.Background(), "tenant-1", repo.request.ID, audit.Event{ActorUserID: "actor-1"})
	if err != nil {
		t.Fatalf("ExportSubjectData returned error: %v", err)
	}
	if data["subject_type"] != "customer" || repo.exportedTenant != "tenant-1" {
		t.Fatalf("unexpected export data=%v tenant=%q", data, repo.exportedTenant)
	}

	if err := svc.AnonymizeSubject(context.Background(), "tenant-1", repo.request.ID, audit.Event{}); err != nil {
		t.Fatalf("AnonymizeSubject returned error: %v", err)
	}
	if !repo.anonymized {
		t.Fatalf("expected subject anonymization")
	}
}

func TestConsentLifecycle(t *testing.T) {
	subjectID := "11111111-1111-1111-1111-111111111111"
	repo := &fakePrivacyRepo{}
	svc := NewService(repo)
	id, err := svc.RecordConsent(context.Background(), "tenant-1", "req-1", ConsentCreateRequest{
		SubjectType:        "customer",
		SubjectID:          &subjectID,
		Purpose:            "marketing",
		ConsentTextVersion: "v1",
		Source:             "web",
	}, audit.Event{ActorUserID: "actor-1"})
	if err != nil {
		t.Fatalf("RecordConsent returned error: %v", err)
	}
	if id == "" || repo.consentTenant != "tenant-1" {
		t.Fatalf("expected tenant-scoped consent, id=%q tenant=%q", id, repo.consentTenant)
	}
	if err := svc.RevokeConsent(context.Background(), "tenant-1", "22222222-2222-2222-2222-222222222222", audit.Event{ActorUserID: "actor-1"}); err != nil {
		t.Fatalf("RevokeConsent returned error: %v", err)
	}
	if !repo.revoked {
		t.Fatalf("expected consent revocation")
	}
}

func TestStatusFlowValidation(t *testing.T) {
	repo := &fakePrivacyRepo{request: privacy.DataSubjectRequest{ID: "22222222-2222-2222-2222-222222222222", TenantID: "tenant-1", Status: "open"}}
	svc := NewService(repo)
	validID := "22222222-2222-2222-2222-222222222222"
	for _, status := range []string{"in_progress", "rejected", "cancelled"} {
		repo.request.Status = "open"
		if err := svc.UpdateRequestStatus(context.Background(), "tenant-1", validID, UpdateStatusRequest{Status: status}, audit.Event{}); err != nil {
			t.Fatalf("status %q should be valid: %v", status, err)
		}
	}
	repo.request.Status = "open"
	if err := svc.UpdateRequestStatus(context.Background(), "tenant-1", validID, UpdateStatusRequest{Status: "open"}, audit.Event{}); err != common.ErrConflict {
		t.Fatalf("expected same-status update to be rejected, got %v", err)
	}
	if err := svc.UpdateRequestStatus(context.Background(), "tenant-1", validID, UpdateStatusRequest{Status: "in_review"}, audit.Event{}); err != common.ErrValidation {
		t.Fatalf("expected legacy status to be rejected, got %v", err)
	}
}

func TestStatusTerminalTransitionsAreRejected(t *testing.T) {
	repo := &fakePrivacyRepo{request: privacy.DataSubjectRequest{ID: "22222222-2222-2222-2222-222222222222", TenantID: "tenant-1", Status: "completed"}}
	svc := NewService(repo)
	for _, tc := range []struct {
		from string
		to   string
	}{
		{"completed", "in_progress"},
		{"completed", "completed"},
		{"rejected", "rejected"},
		{"cancelled", "cancelled"},
		{"cancelled", "open"},
	} {
		repo.request.Status = tc.from
		err := svc.UpdateRequestStatus(context.Background(), "tenant-1", repo.request.ID, UpdateStatusRequest{Status: tc.to}, audit.Event{})
		if err != common.ErrConflict {
			t.Fatalf("expected %s -> %s conflict, got %v", tc.from, tc.to, err)
		}
	}

	repo.request.Status = "in_progress"
	if err := svc.UpdateRequestStatus(context.Background(), "tenant-1", repo.request.ID, UpdateStatusRequest{Status: "completed"}, audit.Event{}); err != nil {
		t.Fatalf("expected in_progress -> completed to be valid: %v", err)
	}
}

func TestCrossTenantRequestAccessIsDeniedByRepositoryScope(t *testing.T) {
	subjectID := "11111111-1111-1111-1111-111111111111"
	repo := &fakePrivacyRepo{
		expectedTenant: "tenant-1",
		request:        privacy.DataSubjectRequest{ID: "22222222-2222-2222-2222-222222222222", TenantID: "tenant-1", SubjectType: "customer", SubjectID: &subjectID},
	}
	svc := NewService(repo)
	_, err := svc.ExportSubjectData(context.Background(), "tenant-2", repo.request.ID, audit.Event{ActorUserID: "actor-1"})
	if err != common.ErrNotFound {
		t.Fatalf("expected cross-tenant export to be denied, got %v", err)
	}
}

type fakePrivacyRepo struct {
	createdTenant  string
	consentTenant  string
	exportedTenant string
	expectedTenant string
	anonymized     bool
	revoked        bool
	request        privacy.DataSubjectRequest
}

func (f *fakePrivacyRepo) CreateRequest(ctx context.Context, tenantID, actorUserID, requestID string, req CreateRequest, event audit.Event) (string, error) {
	f.createdTenant = tenantID
	return "22222222-2222-2222-2222-222222222222", nil
}

func (f *fakePrivacyRepo) ListRequests(ctx context.Context, tenantID string, limit, offset int) ([]privacy.DataSubjectRequest, error) {
	return []privacy.DataSubjectRequest{{ID: "22222222-2222-2222-2222-222222222222", TenantID: tenantID}}, nil
}

func (f *fakePrivacyRepo) GetRequest(ctx context.Context, tenantID, id string) (privacy.DataSubjectRequest, error) {
	if f.expectedTenant != "" && tenantID != f.expectedTenant {
		return privacy.DataSubjectRequest{}, common.ErrNotFound
	}
	return f.request, nil
}

func (f *fakePrivacyRepo) UpdateRequestStatus(ctx context.Context, tenantID, id, previousStatus, status string, notes *string, event audit.Event) error {
	return nil
}

func (f *fakePrivacyRepo) ExportSubjectData(ctx context.Context, tenantID, subjectType, subjectID string, event audit.Event) (map[string]any, error) {
	f.exportedTenant = tenantID
	return map[string]any{"subject_type": subjectType, "id": subjectID}, nil
}

func (f *fakePrivacyRepo) AnonymizeSubject(ctx context.Context, tenantID, subjectType, subjectID string, event audit.Event) error {
	f.anonymized = true
	return nil
}

func (f *fakePrivacyRepo) BlockSubject(ctx context.Context, tenantID, subjectType, subjectID string, event audit.Event) error {
	return nil
}

func (f *fakePrivacyRepo) RecordConsent(ctx context.Context, tenantID, requestID string, req ConsentCreateRequest, event audit.Event) (string, error) {
	f.consentTenant = tenantID
	return "22222222-2222-2222-2222-222222222222", nil
}

func (f *fakePrivacyRepo) ListConsents(ctx context.Context, tenantID string, limit, offset int) ([]privacy.ConsentRecord, error) {
	return []privacy.ConsentRecord{{ID: "22222222-2222-2222-2222-222222222222", TenantID: tenantID}}, nil
}

func (f *fakePrivacyRepo) RevokeConsent(ctx context.Context, tenantID, id string, event audit.Event) error {
	f.revoked = true
	return nil
}

func TestSubjectActionsRejectMalformedRequestBeforeRepositoryAccess(t *testing.T) {
	svc := NewService(nil)
	ctx := context.Background()
	event := audit.Event{}
	if data, err := svc.ExportSubjectData(ctx, "tenant-1", "not-a-uuid", event); data != nil || err != common.ErrValidation {
		t.Fatalf("invalid export: data=%v err=%v", data, err)
	}
	if err := svc.AnonymizeSubject(ctx, "tenant-1", "not-a-uuid", event); err != common.ErrValidation {
		t.Fatalf("invalid anonymization: %v", err)
	}
	if err := svc.BlockSubject(ctx, "tenant-1", "not-a-uuid", event); err != common.ErrValidation {
		t.Fatalf("invalid block: %v", err)
	}
}

func TestConsentRequiresIdentifiedSubject(t *testing.T) {
	blank := "  "
	malformed := "not-a-uuid"
	for _, subjectType := range []string{"user", "customer"} {
		for _, subject := range []*string{nil, &blank, &malformed} {
			repo := &fakePrivacyRepo{}
			svc := NewService(repo)
			id, err := svc.RecordConsent(context.Background(), "tenant-1", "req-1", ConsentCreateRequest{
				SubjectType: subjectType, SubjectID: subject, Purpose: "marketing",
				ConsentTextVersion: "v1", Source: "web",
			}, audit.Event{ActorUserID: "actor-1"})
			if err != common.ErrValidation || id != "" || repo.consentTenant != "" {
				t.Fatalf("unidentified %s consent accepted: id=%q err=%v", subjectType, id, err)
			}
		}
	}
}

func TestCustomerBlockingRequestIsRejected(t *testing.T) {
	repo := &fakePrivacyRepo{}
	svc := NewService(repo)
	subject := "11111111-1111-1111-1111-111111111111"
	id, err := svc.CreateRequest(context.Background(), "tenant-1", "actor-1", "req-1", CreateRequest{
		SubjectType: "customer", SubjectID: &subject, RequestType: "blocking",
	}, audit.Event{ActorUserID: "actor-1"})
	if err != common.ErrValidation || id != "" || repo.createdTenant != "" {
		t.Fatalf("customer blocking request accepted: id=%q err=%v", id, err)
	}
}
