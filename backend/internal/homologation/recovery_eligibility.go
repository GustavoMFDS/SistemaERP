package homologation

// RecoveryEligibility is an internal, read-only classification of the exact
// synthetic lab profile. It is not proof of operator identity or authorization
// to perform a credential mutation. No caller may treat Eligible as such.
type RecoveryEligibility string

const (
	RecoveryEligibleForReview RecoveryEligibility = "ELIGIBLE_FOR_REVIEW"
	RecoveryIdentityMismatch  RecoveryEligibility = "IDENTITY_MISMATCH"
	RecoveryScopeMismatch     RecoveryEligibility = "SCOPE_MISMATCH"
	RecoveryStateUnknown      RecoveryEligibility = "STATE_UNKNOWN"
)

type recoveryLabSnapshot struct {
	// Complete means the collector successfully read all facts in one snapshot.
	complete                                                                          bool
	legalName, tradeName, cnpj, email                                                 string
	companies, users, matchingUsers, memberships, activeMemberships, scopedAdminRoles int
	accountActive                                                                     bool
}

func classifyRecoveryLab(s recoveryLabSnapshot) RecoveryEligibility {
	if !s.complete {
		return RecoveryStateUnknown
	}
	if s.legalName != legacyLabLegalName || s.tradeName != legacyLabTradeName ||
		s.cnpj != legacyLabCNPJ || s.email != legacyLabAdminEmail {
		return RecoveryIdentityMismatch
	}
	// Deliberately do not support multi-company, ambiguous or suspended identity
	// recovery through the synthetic lab profile.
	if s.companies != 1 || s.users != 1 || s.matchingUsers != 1 ||
		s.memberships != 1 || s.activeMemberships != 1 || s.scopedAdminRoles != 1 ||
		!s.accountActive {
		return RecoveryScopeMismatch
	}
	return RecoveryEligibleForReview
}
