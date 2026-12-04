package homologation

import (
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/binary"
	"time"

	"github.com/google/uuid"
)

// recoveryApprovalScope binds a review to the exact installation, verified
// recovery evidence, subject and credential generation. The digests must be
// established by independent verification, not supplied by an unauthenticated
// caller. This is an internal design component, not a credential reset API.
type recoveryApprovalScope struct {
	Installation   [sha256.Size]byte
	BackupReceipt  [sha256.Size]byte
	RestoreReceipt [sha256.Size]byte
	CompanyID      uuid.UUID
	UserID         uuid.UUID
	OperationID    uuid.UUID
	AuthVersion    int64
}

type recoveryReviewApproval struct {
	Scope       recoveryApprovalScope
	IssuedUnix  int64
	ExpiresUnix int64
}

type recoveryApprovalDecision string

const (
	recoveryApprovalRefused    recoveryApprovalDecision = "REFUSED"
	recoveryApprovalReviewOnly recoveryApprovalDecision = "VERIFIED_FOR_REVIEW_ONLY"
)

const recoveryApprovalMaxLifetime = 10 * time.Minute

func (s recoveryApprovalScope) valid() bool {
	return s.Installation != [sha256.Size]byte{} &&
		s.BackupReceipt != [sha256.Size]byte{} &&
		s.RestoreReceipt != [sha256.Size]byte{} &&
		s.BackupReceipt != s.RestoreReceipt &&
		s.CompanyID != uuid.Nil && s.UserID != uuid.Nil &&
		s.OperationID != uuid.Nil && s.AuthVersion >= 0 && s.AuthVersion < (1<<63-1)
}

// Fixed-width, domain-separated encoding. No JSON ambiguity, implicit field
// defaults, or reuse of a signature from a different application protocol.
func (a recoveryReviewApproval) signingBytes() []byte {
	out := []byte("esterium:synthetic-lab:admin-recovery-review:v1\x00")
	s := a.Scope
	out = append(out, s.Installation[:]...)
	out = append(out, s.BackupReceipt[:]...)
	out = append(out, s.RestoreReceipt[:]...)
	out = append(out, s.CompanyID[:]...)
	out = append(out, s.UserID[:]...)
	out = append(out, s.OperationID[:]...)
	out = binary.BigEndian.AppendUint64(out, uint64(s.AuthVersion))
	out = binary.BigEndian.AppendUint64(out, uint64(a.IssuedUnix))
	return binary.BigEndian.AppendUint64(out, uint64(a.ExpiresUnix))
}

// verifyRecoveryReviewApproval is deliberately not an authorization boundary.
// The key must come from an independently established trust anchor, never the
// envelope itself. There is no enrollment or signing facility here. Even a
// valid signature permits review only; it cannot authorize a live mutation.
// A durable operation ledger and transaction-level revalidation remain required.
func verifyRecoveryReviewApproval(expected recoveryApprovalScope, a recoveryReviewApproval, signature []byte, trustedKey ed25519.PublicKey, now time.Time, eligibility RecoveryEligibility) recoveryApprovalDecision {
	if eligibility != RecoveryEligibleForReview || !expected.valid() ||
		a.Scope != expected || len(trustedKey) != ed25519.PublicKeySize ||
		len(signature) != ed25519.SignatureSize {
		return recoveryApprovalRefused
	}
	n := now.Unix()
	if a.IssuedUnix <= 0 || a.ExpiresUnix <= a.IssuedUnix ||
		n < a.IssuedUnix || n >= a.ExpiresUnix ||
		a.ExpiresUnix-a.IssuedUnix > int64(recoveryApprovalMaxLifetime/time.Second) {
		return recoveryApprovalRefused
	}
	if !ed25519.Verify(trustedKey, a.signingBytes(), signature) {
		return recoveryApprovalRefused
	}
	return recoveryApprovalReviewOnly
}

type recoveryLedgerState uint8

const (
	recoveryLedgerUnknown recoveryLedgerState = iota
	recoveryLedgerAbsent
	recoveryLedgerInProgress
	recoveryLedgerCommitted
	recoveryLedgerAborted
)

type recoveryReplayDisposition string

const (
	recoveryReviewNew         recoveryReplayDisposition = "NEW_REVIEW"
	recoveryReviewDoNotRepeat recoveryReplayDisposition = "DO_NOT_REPEAT"
	recoveryReviewInspect     recoveryReplayDisposition = "INSPECT_BEFORE_RETRY"
)

// Pure classification, not a ledger implementation. An absent entry is not
// a lock or a reservation. A transaction must enforce unique operation IDs.
// An aborted ID is still consumed; a fresh review requires a new signed ID.
func classifyRecoveryReplay(state recoveryLedgerState) recoveryReplayDisposition {
	switch state {
	case recoveryLedgerAbsent:
		return recoveryReviewNew
	case recoveryLedgerCommitted, recoveryLedgerAborted:
		return recoveryReviewDoNotRepeat
	default:
		return recoveryReviewInspect
	}
}
