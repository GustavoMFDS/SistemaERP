package homologation

import (
	"errors"
	"testing"

	"github.com/google/uuid"
)

func TestValidateExecutionRequiresLabOptInAndExplicitMutation(t *testing.T) {
	tests := []struct {
		name         string
		appEnv       string
		optIn        string
		action       Action
		apply        bool
		confirmation string
		wantErr      bool
	}{
		{"read-only plan", "homologation", "1", ActionPlan, false, "", false},
		{"apply without switch", "homologation", "1", ActionProvision, false, ConfirmPhrase, true},
		{"apply without phrase", "homologation", "1", ActionProvision, true, "", true},
		{"wrong phrase", "homologation", "1", ActionRevoke, true, "yes", true},
		{"production environment", "production", "1", ActionPlan, false, "", true},
		{"missing opt-in", "homologation", "", ActionPlan, false, "", true},
		{"unknown action", "homologation", "1", Action("delete-company"), true, ConfirmPhrase, true},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			err := ValidateExecution(tt.appEnv, tt.optIn, tt.action, tt.apply, tt.confirmation, false, "", "", "")
			if (err != nil) != tt.wantErr {
				t.Fatalf("ValidateExecution() error=%v, wantErr=%v", err, tt.wantErr)
			}
		})
	}
}

func TestValidateInsecureDatabaseModeOnlyForDisposableHostedRunner(t *testing.T) {
	if err := ValidateExecution("homologation", "1", ActionPlan, false, "", true, "true", "github-hosted", "1"); err != nil {
		t.Fatalf("hosted disposable CI should allow its isolated mode: %v", err)
	}
	for _, env := range []struct {
		actions, runner, disposable string
	}{
		{"", "github-hosted", "1"},
		{"true", "self-hosted", "1"},
		{"true", "github-hosted", ""},
	} {
		if err := ValidateExecution("homologation", "1", ActionPlan, false, "", true, env.actions, env.runner, env.disposable); !errors.Is(err, ErrUnsafeState) {
			t.Fatalf("insecure CI accepted environment %+v: %v", env, err)
		}
	}
}

func TestValidateDatabaseURLRequiresLoopbackAndVerifyFull(t *testing.T) {
	tests := []struct {
		name      string
		raw       string
		ci        bool
		wantHost  string
		wantError bool
	}{
		{"verified loopback", "postgres://esterium@localhost/app?sslmode=verify-full", false, "localhost", false},
		{"verified ipv4 loopback", "postgres://esterium@127.0.0.1/app?sslmode=verify-full", false, "127.0.0.1", false},
		{"remote host", "postgres://esterium@example.com/app?sslmode=verify-full", false, "", true},
		{"missing TLS", "postgres://esterium@localhost/app?sslmode=disable", false, "", true},
		{"CI TLS exception", "postgres://esterium@localhost/app?sslmode=disable", true, "localhost", false},
		{"missing identity", "postgres://localhost/app?sslmode=verify-full", false, "", true},
		{"weak mode", "postgres://esterium@localhost/app?sslmode=require", true, "", true},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			host, err := ValidateDatabaseURL(tt.raw, tt.ci)
			if (err != nil) != tt.wantError {
				t.Fatalf("ValidateDatabaseURL() error=%v, wantError=%v", err, tt.wantError)
			}
			if err == nil && host != tt.wantHost {
				t.Fatalf("host=%q, want %q", host, tt.wantHost)
			}
		})
	}
}

func TestValidatePasswords(t *testing.T) {
	tests := []struct {
		name  string
		a, b  []byte
		valid bool
	}{
		{"distinct valid", []byte("Homologation-A9!"), []byte("Homologation-B9!"), true},
		{"same values", []byte("Homologation-A9!"), []byte("Homologation-A9!"), false},
		{"too short", []byte("short"), []byte("Homologation-B9!"), false},
		{"bcrypt byte limit", []byte("1234567890123456789012345678901234567890123456789012345678901234567890123"), []byte("Homologation-B9!"), false},
		{"newline", []byte("Homologation-A9!\n"), []byte("Homologation-B9!"), false},
		{"invalid utf8", []byte{0xff, 0xfe, 0xfd, 0xfc, 0xfb, 0xfa, 0xf9, 0xf8, 0xf7, 0xf6, 0xf5, 0xf4}, []byte("Homologation-B9!"), false},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			err := ValidatePasswords(tt.a, tt.b)
			if (err == nil) != tt.valid {
				t.Fatalf("ValidatePasswords() error=%v, valid=%v", err, tt.valid)
			}
		})
	}
}

func TestSanitizedDiagnosticCodeIsBounded(t *testing.T) {
	for _, tt := range []struct {
		name string
		err  error
		want string
	}{
		{name: "unsafe state remains generic", err: ErrUnsafeState, want: "refused"},
		{name: "fixture conflict", err: ErrFixtureConflict, want: "fixture-conflict"},
		{name: "base company", err: preconditionFailure("base-company"), want: "base-company"},
		{name: "operational table name", err: preconditionFailure("operational-data:setup_step_reviews"), want: "operational-data-setup_step_reviews"},
		{name: "unknown internal value", err: preconditionFailure("sensitive-value"), want: "precondition"},
		{name: "unknown table name", err: preconditionFailure("operational-data:private_table"), want: "precondition"},
		{name: "technical identity state", err: preconditionFailure("technical-identity"), want: "technical-identity"},
	} {
		t.Run(tt.name, func(t *testing.T) {
			if got := SanitizedDiagnosticCode(tt.err); got != tt.want {
				t.Fatalf("SanitizedDiagnosticCode() = %q, want %q", got, tt.want)
			}
		})
	}
}

func TestHomologationBaseIdentityMustMatchExactAllowlist(t *testing.T) {
	tests := []struct {
		name      string
		legalName string
		tradeName string
		cnpj      string
		want      bool
	}{
		{name: "fresh bootstrap placeholder", legalName: "Empresa Padrão", tradeName: "Empresa Padrão", cnpj: "00000000000000", want: true},
		{name: "explicit synthetic lab bootstrap", legalName: homologationBaseName, tradeName: homologationBaseName, cnpj: homologationBaseCNPJ, want: true},
		{name: "synthetic marker with changed trade name", legalName: homologationBaseName, tradeName: "Loja Real", cnpj: homologationBaseCNPJ},
		{name: "synthetic marker with different cnpj", legalName: homologationBaseName, tradeName: homologationBaseName, cnpj: "00000000000191"},
		{name: "placeholder cnpj with edited legal name", legalName: "Loja Real", tradeName: "Empresa Padrão", cnpj: "00000000000000"},
		{name: "placeholder cnpj with edited trade name", legalName: "Empresa Padrão", tradeName: "Loja Real", cnpj: "00000000000000"},
		{name: "real company identity", legalName: "Loja Real", tradeName: "Loja Real", cnpj: "12345678000199"},
		{name: "placeholder names with a real cnpj", legalName: "Empresa Padrão", tradeName: "Empresa Padrão", cnpj: "12345678000199"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			if got := isAllowedHomologationBaseCompany(tt.legalName, tt.tradeName, tt.cnpj); got != tt.want {
				t.Fatalf("isAllowedHomologationBaseCompany(%q, %q, %q) = %t, want %t", tt.legalName, tt.tradeName, tt.cnpj, got, tt.want)
			}
		})
	}
}

func TestFixtureIDsAreStableAndDistinct(t *testing.T) {
	first := ids()
	second := ids()
	if first != second {
		t.Fatal("fixture identifiers changed between calls")
	}
	all := []string{first.companyB, first.sharedUser, first.firstUser, first.categoryA, first.categoryB,
		first.productA, first.productB, first.customerA, first.customerB, first.registerA, first.registerB,
		first.movementA, first.movementB}
	seen := make(map[string]bool, len(all))
	for _, id := range all {
		if _, err := uuid.Parse(id); err != nil || seen[id] {
			t.Fatalf("fixture identifier is invalid or duplicated: %q", id)
		}
		seen[id] = true
	}
}
