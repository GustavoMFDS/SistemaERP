package homologation

import (
	"crypto/ed25519"
	"crypto/sha256"
	"testing"
	"time"

	"github.com/google/uuid"
)

func TestRecoveryReviewApproval(t *testing.T) {
	// Public deterministic fixture seeds. Never use these keys outside tests.
	key := ed25519.NewKeyFromSeed(make([]byte, ed25519.SeedSize))
	otherSeed := make([]byte, ed25519.SeedSize)
	otherSeed[0] = 1
	other := ed25519.NewKeyFromSeed(otherSeed)
	pub := key.Public().(ed25519.PublicKey)
	now := time.Unix(1800000000, 0)
	s := recoveryApprovalScope{
		Installation:   sha256.Sum256([]byte("fixture-installation")),
		BackupReceipt:  sha256.Sum256([]byte("fixture-backup")),
		RestoreReceipt: sha256.Sum256([]byte("fixture-restore")),
		CompanyID:      uuid.MustParse("10000000-0000-4000-8000-000000000001"),
		UserID:         uuid.MustParse("10000000-0000-4000-8000-000000000002"),
		OperationID:    uuid.MustParse("10000000-0000-4000-8000-000000000003"),
		AuthVersion:    7,
	}
	a := recoveryReviewApproval{Scope: s, IssuedUnix: now.Unix() - 60, ExpiresUnix: now.Unix() + 60}
	sig := ed25519.Sign(key, a.signingBytes())
	check := func(t *testing.T, expected recoveryApprovalScope, approval recoveryReviewApproval, signature []byte, trusted ed25519.PublicKey, clock time.Time, eligible RecoveryEligibility, want recoveryApprovalDecision) {
		t.Helper()
		if got := verifyRecoveryReviewApproval(expected, approval, signature, trusted, clock, eligible); got != want {
			t.Fatalf("decision = %q; want %q", got, want)
		}
	}
	t.Run("initial version zero", func(t *testing.T) {
		x := a
		x.Scope.AuthVersion = 0
		check(t, x.Scope, x, ed25519.Sign(key, x.signingBytes()), pub, now, RecoveryEligibleForReview, recoveryApprovalReviewOnly)
	})
	t.Run("valid is review only", func(t *testing.T) {
		check(t, s, a, sig, pub, now, RecoveryEligibleForReview, recoveryApprovalReviewOnly)
	})
	for _, tc := range []struct {
		name   string
		change func(*recoveryApprovalScope)
	}{
		{"installation", func(x *recoveryApprovalScope) { x.Installation[0] ^= 1 }},
		{"backup receipt", func(x *recoveryApprovalScope) { x.BackupReceipt[0] ^= 1 }},
		{"restore receipt", func(x *recoveryApprovalScope) { x.RestoreReceipt[0] ^= 1 }},
		{"company", func(x *recoveryApprovalScope) { x.CompanyID[0] ^= 1 }},
		{"user", func(x *recoveryApprovalScope) { x.UserID[0] ^= 1 }},
		{"operation", func(x *recoveryApprovalScope) { x.OperationID[0] ^= 1 }},
		{"credential version", func(x *recoveryApprovalScope) { x.AuthVersion++ }},
	} {
		t.Run("changed expected "+tc.name, func(t *testing.T) {
			changed := s
			tc.change(&changed)
			check(t, changed, a, sig, pub, now, RecoveryEligibleForReview, recoveryApprovalRefused)
		})
		t.Run("tampered signed "+tc.name, func(t *testing.T) {
			changed := a
			tc.change(&changed.Scope)
			check(t, changed.Scope, changed, sig, pub, now, RecoveryEligibleForReview, recoveryApprovalRefused)
		})
	}
	t.Run("unknown key", func(t *testing.T) {
		check(t, s, a, sig, other.Public().(ed25519.PublicKey), now, RecoveryEligibleForReview, recoveryApprovalRefused)
	})
	t.Run("missing key", func(t *testing.T) { check(t, s, a, sig, nil, now, RecoveryEligibleForReview, recoveryApprovalRefused) })
	t.Run("truncated key", func(t *testing.T) {
		check(t, s, a, sig, pub[:31], now, RecoveryEligibleForReview, recoveryApprovalRefused)
	})
	t.Run("missing signature", func(t *testing.T) { check(t, s, a, nil, pub, now, RecoveryEligibleForReview, recoveryApprovalRefused) })
	t.Run("tampered signature", func(t *testing.T) {
		x := append([]byte(nil), sig...)
		x[0] ^= 1
		check(t, s, a, x, pub, now, RecoveryEligibleForReview, recoveryApprovalRefused)
	})
	t.Run("expired boundary", func(t *testing.T) {
		check(t, s, a, sig, pub, time.Unix(a.ExpiresUnix, 0), RecoveryEligibleForReview, recoveryApprovalRefused)
	})
	t.Run("not yet valid", func(t *testing.T) {
		check(t, s, a, sig, pub, time.Unix(a.IssuedUnix-1, 0), RecoveryEligibleForReview, recoveryApprovalRefused)
	})
	t.Run("issue boundary", func(t *testing.T) {
		check(t, s, a, sig, pub, time.Unix(a.IssuedUnix, 0), RecoveryEligibleForReview, recoveryApprovalReviewOnly)
	})
	t.Run("ineligible lab", func(t *testing.T) { check(t, s, a, sig, pub, now, RecoveryScopeMismatch, recoveryApprovalRefused) })
	t.Run("unknown lab", func(t *testing.T) { check(t, s, a, sig, pub, now, RecoveryStateUnknown, recoveryApprovalRefused) })
	for _, tc := range []struct {
		name   string
		change func(*recoveryReviewApproval)
	}{
		{"missing installation", func(x *recoveryReviewApproval) { x.Scope.Installation = [sha256.Size]byte{} }},
		{"missing backup", func(x *recoveryReviewApproval) { x.Scope.BackupReceipt = [sha256.Size]byte{} }},
		{"missing restore", func(x *recoveryReviewApproval) { x.Scope.RestoreReceipt = [sha256.Size]byte{} }},
		{"same backup and restore", func(x *recoveryReviewApproval) { x.Scope.RestoreReceipt = x.Scope.BackupReceipt }},
		{"missing company", func(x *recoveryReviewApproval) { x.Scope.CompanyID = uuid.Nil }},
		{"missing user", func(x *recoveryReviewApproval) { x.Scope.UserID = uuid.Nil }},
		{"missing operation", func(x *recoveryReviewApproval) { x.Scope.OperationID = uuid.Nil }},
		{"maximum version", func(x *recoveryReviewApproval) { x.Scope.AuthVersion = 1<<63 - 1 }},
		{"negative version", func(x *recoveryReviewApproval) { x.Scope.AuthVersion = -1 }},
		{"excess lifetime", func(x *recoveryReviewApproval) { x.ExpiresUnix = x.IssuedUnix + 601 }},
		{"zero lifetime", func(x *recoveryReviewApproval) { x.ExpiresUnix = x.IssuedUnix }},
		{"negative issue", func(x *recoveryReviewApproval) { x.IssuedUnix = -1 }},
		{"inverted times", func(x *recoveryReviewApproval) { x.ExpiresUnix = x.IssuedUnix - 1 }},
	} {
		t.Run("signed invalid "+tc.name, func(t *testing.T) {
			x := a
			tc.change(&x)
			signed := ed25519.Sign(key, x.signingBytes())
			check(t, x.Scope, x, signed, pub, now, RecoveryEligibleForReview, recoveryApprovalRefused)
		})
	}
}

func TestRecoveryReplayDisposition(t *testing.T) {
	for _, tc := range []struct {
		state recoveryLedgerState
		want  recoveryReplayDisposition
	}{
		{recoveryLedgerUnknown, recoveryReviewInspect},
		{recoveryLedgerAbsent, recoveryReviewNew},
		{recoveryLedgerInProgress, recoveryReviewInspect},
		{recoveryLedgerCommitted, recoveryReviewDoNotRepeat},
		{recoveryLedgerAborted, recoveryReviewDoNotRepeat},
		{recoveryLedgerState(255), recoveryReviewInspect},
	} {
		if got := classifyRecoveryReplay(tc.state); got != tc.want {
			t.Fatalf("state %d: got %q; want %q", tc.state, got, tc.want)
		}
	}
}
