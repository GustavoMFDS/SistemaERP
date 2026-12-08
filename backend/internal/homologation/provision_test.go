package homologation

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"encoding/pem"
	"errors"
	"fmt"
	"math/big"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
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
	rootCA := url.QueryEscape(`C:\ProgramData\Esterium\PostgresApplication\postgres-ca.crt`)
	tests := []struct {
		name      string
		raw       string
		ci        bool
		wantHost  string
		wantError bool
	}{
		{"verified loopback", "postgres://esterium:secret@localhost:5432/app?sslmode=verify-full&sslrootcert=" + rootCA, false, "localhost", false},
		{"verified ipv4 loopback", "postgres://esterium:secret@127.0.0.1:55432/app?sslmode=verify-full&sslrootcert=" + rootCA, false, "127.0.0.1", false},
		{"verified ipv6 loopback", "postgres://esterium:secret@[::1]:5432/app?sslmode=verify-full&sslrootcert=" + rootCA, false, "::1", false},
		{"remote host", "postgres://esterium:secret@example.com:5432/app?sslmode=verify-full&sslrootcert=" + rootCA, false, "", true},
		{"missing TLS", "postgres://esterium:secret@localhost:5432/app?sslmode=disable", false, "", true},
		{"CI TLS exception", "postgres://esterium:secret@localhost:5432/app?sslmode=disable", true, "localhost", false},
		{"missing identity", "postgres://localhost:5432/app?sslmode=verify-full&sslrootcert=" + rootCA, false, "", true},
		{"missing password", "postgres://esterium@localhost:5432/app?sslmode=verify-full&sslrootcert=" + rootCA, false, "", true},
		{"weak mode", "postgres://esterium:secret@localhost:5432/app?sslmode=require&sslrootcert=" + rootCA, true, "", true},
		{"duplicate sslmode", "postgres://esterium:secret@localhost:5432/app?sslmode=verify-full&sslmode=disable&sslrootcert=" + rootCA, true, "", true},
		{"duplicate root cert", "postgres://esterium:secret@localhost:5432/app?sslmode=verify-full&sslrootcert=" + rootCA + "&sslrootcert=" + rootCA, false, "", true},
		{"query host override", "postgres://esterium:secret@localhost:5432/app?sslmode=verify-full&sslrootcert=" + rootCA + "&host=192.0.2.10", false, "", true},
		{"query hostaddr override", "postgres://esterium:secret@localhost:5432/app?sslmode=verify-full&sslrootcert=" + rootCA + "&hostaddr=192.0.2.10", false, "", true},
		{"multiple hosts", "postgres://esterium:secret@localhost,127.0.0.1:5432/app?sslmode=verify-full&sslrootcert=" + rootCA, false, "", true},
		{"missing explicit port", "postgres://esterium:secret@localhost/app?sslmode=verify-full&sslrootcert=" + rootCA, false, "", true},
		{"fragment", "postgres://esterium:secret@localhost:5432/app?sslmode=verify-full&sslrootcert=" + rootCA + "#ignored", false, "", true},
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

func TestParsePoolConfigVerifiesEffectivePGXSettings(t *testing.T) {
	for _, name := range []string{
		"PGHOST", "PGHOSTADDR", "PGPORT", "PGDATABASE", "PGUSER", "PGPASSWORD", "PGPASSFILE",
		"PGAPPNAME", "PGCONNECT_TIMEOUT", "PGSSLMODE", "PGSSLKEY", "PGSSLCERT", "PGSSLSNI",
		"PGSSLROOTCERT", "PGSSLPASSWORD", "PGSSLNEGOTIATION", "PGTARGETSESSIONATTRS",
		"PGSERVICE", "PGSERVICEFILE", "PGTZ", "PGOPTIONS", "PGMINPROTOCOLVERSION", "PGMAXPROTOCOLVERSION",
	} {
		t.Setenv(name, "")
	}
	rootCA := writeTestRootCertificate(t)
	raw := "postgres://esterium_app:synthetic-password@localhost:55432/esterium?sslmode=verify-full&sslrootcert=" + url.QueryEscape(rootCA)
	config, err := ParsePoolConfig(raw, false)
	if err != nil {
		t.Fatalf("ParsePoolConfig() error=%v", err)
	}
	if config.ConnConfig.Host != "localhost" || config.ConnConfig.Port != 55432 || config.ConnConfig.Database != "esterium" ||
		config.ConnConfig.User != "esterium_app" || config.ConnConfig.Password != "synthetic-password" ||
		config.ConnConfig.TLSConfig == nil || config.ConnConfig.TLSConfig.InsecureSkipVerify ||
		config.ConnConfig.TLSConfig.ServerName != "localhost" || config.ConnConfig.TLSConfig.RootCAs == nil ||
		len(config.ConnConfig.Fallbacks) != 0 {
		t.Fatalf("pgx effective connection settings did not match the explicit URL: %+v", config.ConnConfig)
	}
	settings, err := parseDatabaseURL(raw, false)
	if err != nil {
		t.Fatal(err)
	}
	config.ConnConfig.Host = "192.0.2.10"
	if err := validateEffectivePoolConfig(settings, config); !errors.Is(err, ErrUnsafeState) {
		t.Fatalf("effective host override accepted: %v", err)
	}
}

func TestParsePoolConfigRejectsInheritedPostgresOverrides(t *testing.T) {
	t.Setenv("PGHOST", "192.0.2.10")
	if _, err := ParsePoolConfig("postgres://esterium_app:secret@localhost:5432/esterium?sslmode=disable", true); !errors.Is(err, ErrUnsafeState) {
		t.Fatalf("inherited PGHOST override accepted: %v", err)
	}
	for _, entry := range []string{
		"PGSSLMODE=disable", "PGSSLROOTCERT=C:\\untrusted\\ca.crt", "PGSERVICE=other", "PGOPTIONS=-csearch_path=other",
	} {
		if err := ValidatePostgresEnvironment([]string{entry}); !errors.Is(err, ErrUnsafeState) {
			t.Errorf("ValidatePostgresEnvironment(%q) = %v", entry, err)
		}
	}
	if err := ValidatePostgresEnvironment([]string{"PGHOST="}); err != nil {
		t.Fatalf("empty inherited variable cannot override pgx: %v", err)
	}
}

func writeTestRootCertificate(t *testing.T) string {
	t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	now := time.Now()
	template := &x509.Certificate{
		SerialNumber: big.NewInt(1), NotBefore: now.Add(-time.Hour), NotAfter: now.Add(time.Hour),
		IsCA: true, BasicConstraintsValid: true, KeyUsage: x509.KeyUsageCertSign,
	}
	der, err := x509.CreateCertificate(rand.Reader, template, template, &key.PublicKey, key)
	if err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(t.TempDir(), "test-root.crt")
	if err := os.WriteFile(path, pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der}), 0600); err != nil {
		t.Fatal(err)
	}
	return path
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
		{name: "revoked membership is terminal", err: ErrMembershipRevoked, want: "membership-revoked"},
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
		{name: "exact legacy homologation lab", legalName: legacyLabLegalName, tradeName: legacyLabTradeName, cnpj: legacyLabCNPJ, want: true},
		{name: "legacy lab altered legal name", legalName: "Esterium Final Laboratory Ltda", tradeName: legacyLabTradeName, cnpj: legacyLabCNPJ},
		{name: "legacy lab altered trade name", legalName: legacyLabLegalName, tradeName: "Loja Real", cnpj: legacyLabCNPJ},
		{name: "legacy lab altered cnpj", legalName: legacyLabLegalName, tradeName: legacyLabTradeName, cnpj: "00000000000190"},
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

func TestCheckInitialDatabaseRequiresExactLegacyAdminAndEmptyBusinessTables(t *testing.T) {
	clean := &initialDatabaseReader{legacyAdmin: true}
	if err := checkInitialDatabase(t.Context(), clean, fixtureIDs{}); err != nil {
		t.Fatalf("exact legacy lab on a clean initial database was refused: %v", err)
	}

	wrongAdmin := &initialDatabaseReader{legacyAdmin: false}
	if err := checkInitialDatabase(t.Context(), wrongAdmin, fixtureIDs{}); SanitizedDiagnosticCode(err) != "bootstrap-admin" {
		t.Fatalf("legacy identity without its exact active administrator was not refused: %v", err)
	}

	populated := &initialDatabaseReader{legacyAdmin: true, populated: true}
	if err := checkInitialDatabase(t.Context(), populated, fixtureIDs{}); SanitizedDiagnosticCode(err) != "operational-data-sales" {
		t.Fatalf("populated legacy lab base was not refused: code=%q err=%v", SanitizedDiagnosticCode(err), err)
	}
}

type initialDatabaseReader struct {
	legacyAdmin bool
	populated   bool
}

func (r *initialDatabaseReader) QueryRow(_ context.Context, query string, _ ...any) pgx.Row {
	return initialDatabaseRow{query: query, legacyAdmin: r.legacyAdmin, populated: r.populated}
}

type initialDatabaseRow struct {
	query       string
	legacyAdmin bool
	populated   bool
}

func (r initialDatabaseRow) Scan(dest ...any) error {
	if len(dest) == 4 && strings.Contains(r.query, "legal_name") {
		values := []any{"legacy-company-id", legacyLabLegalName, legacyLabTradeName, legacyLabCNPJ}
		for i, target := range dest {
			value, ok := target.(*string)
			if !ok {
				return fmt.Errorf("unexpected fake company scan target %T", target)
			}
			*value = values[i].(string)
		}
		return nil
	}
	if len(dest) == 4 {
		for _, target := range dest {
			value, ok := target.(*int)
			if !ok {
				return fmt.Errorf("unexpected fake count scan target %T", target)
			}
			*value = 1
		}
		return nil
	}
	if len(dest) != 1 {
		return fmt.Errorf("unexpected fake row scan arity %d", len(dest))
	}
	switch target := dest[0].(type) {
	case *int:
		if strings.Contains(r.query, "FROM companies") {
			*target = 1
		} else {
			*target = 0
		}
	case *bool:
		*target = false
		if strings.Contains(r.query, "u.email=$2") {
			*target = r.legacyAdmin
		} else if strings.Contains(r.query, "r.name='admin'") {
			*target = true
		}
		if r.populated && strings.Contains(r.query, " OR ") {
			*target = true
		}
		if strings.Contains(r.query, "FROM sales LIMIT 1") {
			*target = r.populated
		}
	case *string:
		*target = "legacy-company-id"
	default:
		return fmt.Errorf("unexpected fake row scan target %T", dest[0])
	}
	return nil
}

func TestFixtureTransactionTablesAreSortedUniqueAndCoverWrites(t *testing.T) {
	required := []string{"audit_logs", "cash_sessions", "companies", "fiscal_worker_identities", "products", "sales", "schema_migrations", "user_tenant_roles"}
	seen := make(map[string]struct{}, len(fixtureTransactionTables))
	last := ""
	for _, table := range fixtureTransactionTables {
		if table <= last {
			t.Fatalf("fixture locks are not unique and sorted: %q after %q", table, last)
		}
		seen[table] = struct{}{}
		last = table
	}
	for _, table := range required {
		if _, ok := seen[table]; !ok {
			t.Errorf("fixture lock inventory omits %q", table)
		}
	}
}

func TestRevocationIsTerminalAndSuspensionRemainsReversible(t *testing.T) {
	if err := validateMembershipTransition(ActionActivate, StateRevoked); !errors.Is(err, ErrMembershipRevoked) {
		t.Fatalf("activate after revoke error=%v, want ErrMembershipRevoked", err)
	}
	state := StateRevoked
	_ = validateMembershipTransition(ActionActivate, state)
	if state != StateRevoked {
		t.Fatalf("rejected activation changed state to %q", state)
	}
	if err := validateMembershipTransition(ActionActivate, StateSuspended); err != nil {
		t.Fatalf("suspension should remain reversible: %v", err)
	}
}

func TestOpenCashBlocksSuspensionAndRevocation(t *testing.T) {
	for _, action := range []Action{ActionSuspend, ActionRevoke} {
		if err := validateCashSessionBeforeMembershipChange(action, true); !errors.Is(err, ErrOpenCash) {
			t.Errorf("%s with open cash error=%v, want ErrOpenCash", action, err)
		}
		if err := validateCashSessionBeforeMembershipChange(action, false); err != nil {
			t.Errorf("%s with closed cash should pass: %v", action, err)
		}
	}
	if err := validateCashSessionBeforeMembershipChange(ActionActivate, true); err != nil {
		t.Fatalf("activate with an open cash session should remain available: %v", err)
	}
}
