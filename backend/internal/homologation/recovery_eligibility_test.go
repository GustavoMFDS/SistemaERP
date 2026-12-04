package homologation

import "testing"

func TestRecoveryLabEligibility(t *testing.T) {
	baseline := recoveryLabSnapshot{
		complete: true, legalName: legacyLabLegalName, tradeName: legacyLabTradeName,
		cnpj: legacyLabCNPJ, email: legacyLabAdminEmail, companies: 1, users: 1,
		matchingUsers: 1, memberships: 1, activeMemberships: 1, scopedAdminRoles: 1, accountActive: true,
	}
	cases := []struct {
		name   string
		change func(*recoveryLabSnapshot)
		want   RecoveryEligibility
	}{
		{"exact synthetic profile", func(*recoveryLabSnapshot) {}, RecoveryEligibleForReview},
		{"incomplete read", func(s *recoveryLabSnapshot) { s.complete = false }, RecoveryStateUnknown},
		{"different company name", func(s *recoveryLabSnapshot) { s.legalName = "Other" }, RecoveryIdentityMismatch},
		{"different trade name", func(s *recoveryLabSnapshot) { s.tradeName = "Other" }, RecoveryIdentityMismatch},
		{"different company document", func(s *recoveryLabSnapshot) { s.cnpj = "00000000000190" }, RecoveryIdentityMismatch},
		{"different administrator", func(s *recoveryLabSnapshot) { s.email = "other@esterium.invalid" }, RecoveryIdentityMismatch},
		{"extra company", func(s *recoveryLabSnapshot) { s.companies = 2 }, RecoveryScopeMismatch},
		{"extra user", func(s *recoveryLabSnapshot) { s.users = 2 }, RecoveryScopeMismatch},
		{"missing administrator", func(s *recoveryLabSnapshot) { s.matchingUsers = 0 }, RecoveryScopeMismatch},
		{"duplicate identity", func(s *recoveryLabSnapshot) { s.matchingUsers = 2 }, RecoveryScopeMismatch},
		{"multiple memberships", func(s *recoveryLabSnapshot) { s.memberships = 2 }, RecoveryScopeMismatch},
		{"no membership", func(s *recoveryLabSnapshot) { s.memberships = 0 }, RecoveryScopeMismatch},
		{"suspended membership", func(s *recoveryLabSnapshot) { s.activeMemberships = 0 }, RecoveryScopeMismatch},
		{"no administrator role", func(s *recoveryLabSnapshot) { s.scopedAdminRoles = 0 }, RecoveryScopeMismatch},
		{"ambiguous administrator role", func(s *recoveryLabSnapshot) { s.scopedAdminRoles = 2 }, RecoveryScopeMismatch},
		{"disabled account", func(s *recoveryLabSnapshot) { s.accountActive = false }, RecoveryScopeMismatch},
		{"impossible count", func(s *recoveryLabSnapshot) { s.companies = -1 }, RecoveryScopeMismatch},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got := baseline
			tc.change(&got)
			if actual := classifyRecoveryLab(got); actual != tc.want {
				t.Fatalf("classification = %q; want %q", actual, tc.want)
			}
		})
	}
	if classifyRecoveryLab(recoveryLabSnapshot{}) != RecoveryStateUnknown {
		t.Fatal("zero-value snapshot must fail closed")
	}
}
