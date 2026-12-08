package main

import (
	"testing"

	"github.com/example/sistemaemgo/internal/homologation"
)

func TestFailureLabelForTerminalRevocationIsExplicitAndSanitized(t *testing.T) {
	if got := failureLabel(homologation.ErrMembershipRevoked); got != "FAIL: revoked synthetic membership is terminal; no record was changed." {
		t.Fatalf("failureLabel() = %q", got)
	}
}
