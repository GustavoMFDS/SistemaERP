package homologation

import (
	"context"
	"errors"
	"net/url"
	"strings"
	"unicode/utf8"

	"github.com/example/sistemaemgo/internal/modules/audit"
	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
	"golang.org/x/crypto/bcrypt"
)

const (
	FixtureKey           = "esterium-homologation-two-company-v1"
	ConfirmPhrase        = "I CONFIRM HOMOLOGATION FIXTURE"
	schemaVersion        = 56
	placeholderCNPJ      = "00000000000000"
	homologationBaseName = "Esterium Homologation Synthetic Company [SYNTHETIC-2CO-BASE-01]"
	homologationBaseCNPJ = "00000000000272"
	syntheticCNPJ        = "99999999999999"
)

// Every tenant-owned operational table must be empty before provisioning and
// remain empty except for the exact fixture rows. Keep this inventory aligned
// with migrations so a fixture can never be layered over business state.
// fiscal_worker_identities is global machine state, validated separately as
// the one bounded local-preflight identity created by an active ERP service.
var tenantDataTables = []string{
	"customers", "categories", "products", "inventory_balances", "inventory_movements",
	"cash_registers", "cash_sessions", "sales", "sale_items", "payments", "ledger_entries",
	"expenses", "revenues", "accounts_payable", "accounts_receivable", "invoices", "invoice_xml_files",
	"idempotency_keys", "data_subject_requests", "consent_records", "cash_movements", "cash_session_reconciliations",
	"suppliers", "purchases", "purchase_items", "purchase_receipts", "purchase_receipt_items", "procurement_idempotency_keys",
	"sale_returns", "sale_return_items", "return_idempotency_keys", "payment_reconciliations", "return_refunds",
	"finance_idempotency_keys", "payment_reconciliation_adjustments", "nfce_configs", "fiscal_document_sequences",
	"product_fiscal_profiles", "sale_item_fiscal_snapshots", "invoice_item_tax_calculations", "invoice_fiscal_events",
	"nfce_number_inutilizations", "opening_stock_batches", "setup_step_reviews", "product_import_batches",
	"staff_invitations", "product_images", "product_variations", "sale_fiscal_intents", "invoice_authorized_xml_files",
	"fiscal_dispatch_jobs", "fiscal_preflight_audit_events", "fiscal_emission_preparations",
	"nfce_consult_recovery_jobs", "nfce_auto_homologation_jobs", "staff_password_resets",
}

var (
	ErrUnsafeState       = errors.New("homologation fixture preconditions failed")
	ErrFixtureConflict   = errors.New("homologation fixture state is indeterminate")
	ErrInvalidCredential = errors.New("homologation fixture credentials are invalid")
	ErrOpenCash          = errors.New("homologation fixture has an open cash session")
	ErrCommitUnconfirmed = errors.New("homologation fixture transaction outcome is unconfirmed")
)

type preconditionFailure string

func (e preconditionFailure) Error() string { return ErrUnsafeState.Error() }

// SanitizedDiagnosticCode reports only a fixed precondition category. The CLI
// exposes it solely to the guarded disposable-CI PLAN diagnostic path.
func SanitizedDiagnosticCode(err error) string {
	var failure preconditionFailure
	if errors.As(err, &failure) {
		switch failure {
		case "database-role", "schema-version", "role-permissions", "fixture-query", "technical-identity",
			"base-company", "bootstrap-admin", "bootstrap-memberships", "operational-data":
			return string(failure)
		default:
			if strings.HasPrefix(string(failure), "operational-data:") {
				table := strings.TrimPrefix(string(failure), "operational-data:")
				for _, allowed := range tenantDataTables {
					if table == allowed {
						return "operational-data-" + allowed
					}
				}
			}
			return "precondition"
		}
	}
	switch {
	case errors.Is(err, ErrFixtureConflict):
		return "fixture-conflict"
	case errors.Is(err, ErrInvalidCredential):
		return "invalid-credential"
	case errors.Is(err, ErrOpenCash):
		return "open-cash"
	case errors.Is(err, ErrCommitUnconfirmed):
		return "commit-unconfirmed"
	default:
		return "refused"
	}
}

type Action string

const (
	ActionPlan      Action = "plan"
	ActionProvision Action = "provision"
	ActionSuspend   Action = "suspend"
	ActionActivate  Action = "activate"
	ActionRevoke    Action = "revoke"
)

type MembershipState string

const (
	StateNotProvisioned MembershipState = "not-provisioned"
	StateActive         MembershipState = "active"
	StateSuspended      MembershipState = "suspended"
	StateRevoked        MembershipState = "revoked"
)

type Snapshot struct {
	Membership   MembershipState
	CompanyCount int
}

type reader interface {
	QueryRow(context.Context, string, ...any) pgx.Row
}

type fixtureIDs struct {
	companyB, sharedUser, firstUser string
	categoryA, categoryB            string
	productA, productB              string
	customerA, customerB            string
	registerA, registerB            string
	movementA, movementB            string
}

func ids() fixtureIDs {
	return fixtureIDs{
		companyB:   namedID("company-b"),
		sharedUser: namedID("shared-user"),
		firstUser:  namedID("first-company-only-user"),
		categoryA:  namedID("category-a"), categoryB: namedID("category-b"),
		productA: namedID("product-a"), productB: namedID("product-b"),
		customerA: namedID("customer-a"), customerB: namedID("customer-b"),
		registerA: namedID("cash-register-a"), registerB: namedID("cash-register-b"),
		movementA: namedID("initial-stock-a"), movementB: namedID("initial-stock-b"),
	}
}

func namedID(name string) string {
	return uuid.NewSHA1(uuid.NameSpaceURL, []byte("https://esterium.invalid/"+FixtureKey+"/"+name)).String()
}

func ValidateExecution(appEnv, optIn string, action Action, apply bool, confirmation string,
	allowInsecureCI bool, githubActions, runnerEnvironment, disposableCI string,
) error {
	if appEnv != "homologation" || optIn != "1" {
		return ErrUnsafeState
	}
	switch action {
	case ActionPlan:
		if apply || confirmation != "" {
			return ErrUnsafeState
		}
	case ActionProvision, ActionSuspend, ActionActivate, ActionRevoke:
		if !apply || confirmation != ConfirmPhrase {
			return ErrUnsafeState
		}
	default:
		return ErrUnsafeState
	}
	if allowInsecureCI && (githubActions != "true" || runnerEnvironment != "github-hosted" || disposableCI != "1") {
		return ErrUnsafeState
	}
	return nil
}

func ValidateDatabaseURL(raw string, allowInsecureCI bool) (string, error) {
	u, err := url.Parse(raw)
	if err != nil || u == nil || u.Scheme != "postgres" || u.User == nil || u.User.Username() == "" {
		return "", ErrUnsafeState
	}
	host := strings.ToLower(u.Hostname())
	if host != "localhost" && host != "127.0.0.1" && host != "::1" {
		return "", ErrUnsafeState
	}
	mode := u.Query().Get("sslmode")
	if mode != "verify-full" && !(allowInsecureCI && mode == "disable") {
		return "", ErrUnsafeState
	}
	return host, nil
}

func ValidatePasswords(shared, first []byte) error {
	valid := func(p []byte) bool {
		return utf8.Valid(p) && utf8.RuneCount(p) >= 12 && len(p) <= 72 &&
			strings.TrimSpace(string(p)) != "" && !strings.ContainsAny(string(p), "\r\n\x00")
	}
	if !valid(shared) || !valid(first) || string(shared) == string(first) {
		return ErrInvalidCredential
	}
	return nil
}

func Inspect(ctx context.Context, pool *pgxpool.Pool) (Snapshot, error) {
	if pool == nil {
		return Snapshot{}, ErrUnsafeState
	}
	tx, err := pool.BeginTx(ctx, pgx.TxOptions{IsoLevel: pgx.RepeatableRead, AccessMode: pgx.ReadOnly})
	if err != nil {
		return Snapshot{}, ErrUnsafeState
	}
	defer func() { _ = tx.Rollback(ctx) }()
	return inspectDB(ctx, tx)
}

func Provision(ctx context.Context, pool *pgxpool.Pool, sharedPassword, firstPassword []byte) (Snapshot, bool, error) {
	if pool == nil || ValidatePasswords(sharedPassword, firstPassword) != nil {
		return Snapshot{}, false, ErrInvalidCredential
	}
	sharedHash, err := bcrypt.GenerateFromPassword(sharedPassword, bcrypt.DefaultCost)
	if err != nil {
		return Snapshot{}, false, ErrInvalidCredential
	}
	defer clear(sharedHash)
	firstHash, err := bcrypt.GenerateFromPassword(firstPassword, bcrypt.DefaultCost)
	if err != nil {
		return Snapshot{}, false, ErrInvalidCredential
	}
	defer clear(firstHash)

	tx, err := pool.BeginTx(ctx, pgx.TxOptions{IsoLevel: pgx.ReadCommitted})
	if err != nil {
		return Snapshot{}, false, ErrUnsafeState
	}
	defer func() { _ = tx.Rollback(ctx) }()
	if _, err = tx.Exec(ctx, "SELECT pg_advisory_xact_lock(7316642048912754301)"); err != nil {
		return Snapshot{}, false, ErrUnsafeState
	}
	state, err := inspectDB(ctx, tx)
	if err != nil {
		return Snapshot{}, false, err
	}
	if state.Membership != StateNotProvisioned {
		if err := tx.Commit(ctx); err != nil {
			return Snapshot{}, false, ErrCommitUnconfirmed
		}
		return state, true, nil
	}
	if err := createFixture(ctx, tx, sharedHash, firstHash); err != nil {
		return Snapshot{}, false, err
	}
	state, err = inspectDB(ctx, tx)
	if err != nil || state.Membership != StateActive {
		return Snapshot{}, false, ErrFixtureConflict
	}
	if err := tx.Commit(ctx); err != nil {
		return Snapshot{}, false, ErrCommitUnconfirmed
	}
	return state, false, nil
}

func inspectDB(ctx context.Context, db reader) (Snapshot, error) {
	if err := checkDatabase(ctx, db); err != nil {
		return Snapshot{}, err
	}
	if err := checkLocalFiscalPreflightIdentities(ctx, db); err != nil {
		return Snapshot{}, err
	}
	fixture := ids()
	var markerCount int
	err := db.QueryRow(ctx, "SELECT count(*) FROM companies WHERE id=$1 OR legal_name=$2",
		fixture.companyB, "Esterium Homologation Synthetic Company [SYNTHETIC-2CO-01]").Scan(&markerCount)
	if err != nil {
		return Snapshot{}, preconditionFailure("fixture-query")
	}
	var auditCount int
	if err := db.QueryRow(ctx, "SELECT count(*) FROM audit_logs WHERE action='homologation.synthetic.provision' AND resource_type='homologation_fixture' AND resource_id=$1",
		fixture.companyB).Scan(&auditCount); err != nil {
		return Snapshot{}, preconditionFailure("fixture-query")
	}
	if markerCount == 0 && auditCount == 0 {
		if err := checkInitialDatabase(ctx, db, fixture); err != nil {
			return Snapshot{}, err
		}
		return Snapshot{Membership: StateNotProvisioned, CompanyCount: 1}, nil
	}
	if markerCount != 1 || auditCount == 0 {
		return Snapshot{}, ErrFixtureConflict
	}
	state, err := inspectFixture(ctx, db, fixture)
	if err != nil {
		return Snapshot{}, err
	}
	return state, nil
}

func checkLocalFiscalPreflightIdentities(ctx context.Context, db reader) error {
	var unexpected, active, overlongLease int
	err := db.QueryRow(ctx, "SELECT "+
		"count(*) FILTER (WHERE owner_name !~ '^local-preflight-[0-9a-f]{24}$' OR kind <> 'local_preflight' OR revoked_at IS NOT NULL), "+
		"count(*) FILTER (WHERE active_until > now()), "+
		"count(*) FILTER (WHERE active_until > now() + interval '5 minutes') "+
		"FROM fiscal_worker_identities").Scan(&unexpected, &active, &overlongLease)
	if err != nil || unexpected != 0 || active > 1 || overlongLease != 0 {
		return preconditionFailure("technical-identity")
	}
	return nil
}

func checkDatabase(ctx context.Context, db reader) error {
	var database string
	var privileged bool
	if err := db.QueryRow(ctx, "SELECT current_database(), rolsuper OR rolcreaterole OR rolcreatedb OR rolreplication OR rolbypassrls FROM pg_roles WHERE rolname=current_user").Scan(&database, &privileged); err != nil ||
		database == "" || database == "postgres" || strings.HasPrefix(database, "template") || privileged {
		return preconditionFailure("database-role")
	}
	var version int64
	var dirty bool
	if err := db.QueryRow(ctx, "SELECT version, dirty FROM schema_migrations ORDER BY version DESC LIMIT 1").Scan(&version, &dirty); err != nil || dirty || version < schemaVersion {
		return preconditionFailure("schema-version")
	}
	var managerCanWrite, cashierCanWrite, managerCanSell, cashierCanSell bool
	err := db.QueryRow(ctx, "SELECT "+
		"EXISTS(SELECT 1 FROM roles r JOIN role_permissions rp ON rp.role_id=r.id JOIN permissions p ON p.id=rp.permission_id WHERE r.name='manager' AND p.code='product:write'), "+
		"EXISTS(SELECT 1 FROM roles r JOIN role_permissions rp ON rp.role_id=r.id JOIN permissions p ON p.id=rp.permission_id WHERE r.name='cashier' AND p.code='product:write'), "+
		"EXISTS(SELECT 1 FROM roles r JOIN role_permissions rp ON rp.role_id=r.id JOIN permissions p ON p.id=rp.permission_id WHERE r.name='manager' AND p.code='sale:write'), "+
		"EXISTS(SELECT 1 FROM roles r JOIN role_permissions rp ON rp.role_id=r.id JOIN permissions p ON p.id=rp.permission_id WHERE r.name='cashier' AND p.code='sale:write')").
		Scan(&managerCanWrite, &cashierCanWrite, &managerCanSell, &cashierCanSell)
	if err != nil || !managerCanWrite || cashierCanWrite || !managerCanSell || !cashierCanSell {
		return preconditionFailure("role-permissions")
	}
	return nil
}

func checkInitialDatabase(ctx context.Context, db reader, fixture fixtureIDs) error {
	var companyCount int
	if err := db.QueryRow(ctx, "SELECT count(*) FROM companies").Scan(&companyCount); err != nil || companyCount != 1 {
		return preconditionFailure("base-company")
	}
	var companyID, legalName, tradeName, cnpj string
	if err := db.QueryRow(ctx, "SELECT id::text, legal_name, COALESCE(trade_name,''), cnpj FROM companies ORDER BY created_at, id LIMIT 1").
		Scan(&companyID, &legalName, &tradeName, &cnpj); err != nil ||
		companyID == fixture.companyB || !isAllowedHomologationBaseCompany(legalName, tradeName, cnpj) {
		return preconditionFailure("base-company")
	}
	var activeAdmin bool
	if err := db.QueryRow(ctx, "SELECT EXISTS(SELECT 1 FROM user_tenants ut JOIN users u ON u.id=ut.user_id JOIN user_tenant_roles utr ON utr.user_id=ut.user_id AND utr.tenant_id=ut.tenant_id JOIN roles r ON r.id=utr.role_id WHERE ut.tenant_id=$1 AND ut.active AND u.active AND r.name='admin')", companyID).Scan(&activeAdmin); err != nil || !activeAdmin {
		return preconditionFailure("bootstrap-admin")
	}
	var users, memberships, scopedRoles, legacyRoles int
	if err := db.QueryRow(ctx, "SELECT (SELECT count(*) FROM users), (SELECT count(*) FROM user_tenants), (SELECT count(*) FROM user_tenant_roles), (SELECT count(*) FROM user_roles)").
		Scan(&users, &memberships, &scopedRoles, &legacyRoles); err != nil ||
		users != 1 || memberships != 1 || scopedRoles != 1 || legacyRoles != 1 {
		return preconditionFailure("bootstrap-memberships")
	}
	if err := ensureTenantTablesEmpty(ctx, db, nil); err != nil {
		var failure preconditionFailure
		if errors.As(err, &failure) && strings.HasPrefix(string(failure), "operational-data:") {
			return failure
		}
		return preconditionFailure("operational-data")
	}
	var collisionCount int
	err := db.QueryRow(ctx, "SELECT "+
		"(SELECT count(*) FROM users WHERE id IN ($1,$2) OR email IN ('homologation.shared@esterium.invalid','homologation.first@esterium.invalid') OR username IN ('homologation.shared','homologation.first'))+"+
		"(SELECT count(*) FROM audit_logs WHERE resource_id=$1 OR resource_id=$2)",
		fixture.sharedUser, fixture.firstUser).Scan(&collisionCount)
	if err != nil || collisionCount != 0 {
		return ErrFixtureConflict
	}
	return nil
}

func ensureTenantTablesEmpty(ctx context.Context, db reader, allowed map[string]struct{}) error {
	checks := make([]string, 0, len(tenantDataTables))
	for _, table := range tenantDataTables {
		if _, ok := allowed[table]; ok {
			continue
		}
		checks = append(checks, "EXISTS(SELECT 1 FROM "+table+" LIMIT 1)")
	}
	if len(checks) == 0 {
		return nil
	}
	var hasRows bool
	if err := db.QueryRow(ctx, "SELECT "+strings.Join(checks, " OR ")).Scan(&hasRows); err != nil || hasRows {
		if err == nil && hasRows {
			for _, table := range tenantDataTables {
				if _, ok := allowed[table]; ok {
					continue
				}
				var tableHasRows bool
				if err := db.QueryRow(ctx, "SELECT EXISTS(SELECT 1 FROM "+table+" LIMIT 1)").Scan(&tableHasRows); err != nil {
					return preconditionFailure("operational-data")
				}
				if tableHasRows {
					return preconditionFailure("operational-data:" + table)
				}
			}
		}
		return ErrUnsafeState
	}
	return nil
}

func isAllowedHomologationBaseCompany(legalName, tradeName, cnpj string) bool {
	placeholder := legalName == "Empresa Padrão" && tradeName == "Empresa Padrão" && cnpj == placeholderCNPJ
	syntheticLab := legalName == homologationBaseName && tradeName == homologationBaseName && cnpj == homologationBaseCNPJ
	return placeholder || syntheticLab
}

func createFixture(ctx context.Context, tx pgx.Tx, sharedHash, firstHash []byte) error {
	fixture := ids()
	var companyA string
	if err := tx.QueryRow(ctx, "SELECT id::text FROM companies ORDER BY created_at, id LIMIT 1 FOR UPDATE").Scan(&companyA); err != nil {
		return ErrUnsafeState
	}
	companyName := "Esterium Homologation Synthetic Company [SYNTHETIC-2CO-01]"
	if _, err := tx.Exec(ctx, "INSERT INTO companies(id,legal_name,trade_name,cnpj) VALUES($1,$2,$2,$3)",
		fixture.companyB, companyName, syntheticCNPJ); err != nil {
		return ErrFixtureConflict
	}
	if _, err := tx.Exec(ctx, "INSERT INTO users(id,email,username,name,password_hash,active) VALUES($1,'homologation.shared@esterium.invalid','homologation.shared','Usuário Sintético Compartilhado',$2,true),($3,'homologation.first@esterium.invalid','homologation.first','Usuário Sintético Empresa A',$4,true)",
		fixture.sharedUser, string(sharedHash), fixture.firstUser, string(firstHash)); err != nil {
		return ErrFixtureConflict
	}
	if err := addMembership(ctx, tx, fixture.sharedUser, companyA, "manager", 0); err != nil {
		return err
	}
	if err := addMembership(ctx, tx, fixture.sharedUser, fixture.companyB, "cashier", 1); err != nil {
		return err
	}
	if err := addMembership(ctx, tx, fixture.firstUser, companyA, "cashier", 0); err != nil {
		return err
	}
	if err := addBusinessFixture(ctx, tx, companyA, fixture.sharedUser, fixture.categoryA, fixture.productA,
		fixture.customerA, fixture.registerA, fixture.movementA, "A"); err != nil {
		return err
	}
	if err := addBusinessFixture(ctx, tx, fixture.companyB, fixture.sharedUser, fixture.categoryB, fixture.productB,
		fixture.customerB, fixture.registerB, fixture.movementB, "B"); err != nil {
		return err
	}
	if err := audit.New(nil, nil).RecordTx(ctx, tx, audit.Event{
		TenantID: fixture.companyB, ActorUserID: fixture.sharedUser,
		Action: "homologation.synthetic.provision", ResourceType: "homologation_fixture",
		ResourceID: fixture.companyB,
		Metadata:   map[string]any{"fixture_key": FixtureKey, "scope": "synthetic_non_fiscal"},
	}); err != nil {
		return ErrFixtureConflict
	}
	return nil
}

func addMembership(ctx context.Context, tx pgx.Tx, userID, tenantID, role string, defaultOrderMicros int) error {
	tag, err := tx.Exec(ctx, "INSERT INTO user_tenants(user_id,tenant_id,active,created_at) VALUES($1,$2,true,now()+($3 * interval '1 microsecond'))", userID, tenantID, defaultOrderMicros)
	if err != nil || tag.RowsAffected() != 1 {
		return ErrFixtureConflict
	}
	tag, err = tx.Exec(ctx, "INSERT INTO user_tenant_roles(user_id,tenant_id,role_id) SELECT $1,$2,id FROM roles WHERE name=$3", userID, tenantID, role)
	if err != nil || tag.RowsAffected() != 1 {
		return ErrUnsafeState
	}
	return nil
}

func addBusinessFixture(ctx context.Context, tx pgx.Tx, tenantID, actorID, categoryID, productID,
	customerID, registerID, movementID, label string,
) error {
	categoryName := "Categoria Sintética " + label
	productName := "Produto Sintético " + label
	customerName := "Cliente Sintético " + label
	registerName := "Caixa Sintético " + label
	if _, err := tx.Exec(ctx, "INSERT INTO categories(id,tenant_id,name) VALUES($1,$2,$3)", categoryID, tenantID, categoryName); err != nil {
		return ErrFixtureConflict
	}
	if _, err := tx.Exec(ctx, "INSERT INTO products(id,tenant_id,category_id,sku,name,description,unit,cost_price,price_cash,min_stock,active) VALUES($1,$2,$3,$4,$5,'Registro fictício para homologação não fiscal','un',1.00,2.50,2.000,true)",
		productID, tenantID, categoryID, "SYNTHETIC-"+label+"-001", productName); err != nil {
		return ErrFixtureConflict
	}
	if _, err := tx.Exec(ctx, "INSERT INTO customers(id,tenant_id,name,document,email,phone) VALUES($1,$2,$3,NULL,NULL,NULL)", customerID, tenantID, customerName); err != nil {
		return ErrFixtureConflict
	}
	if _, err := tx.Exec(ctx, "INSERT INTO cash_registers(id,tenant_id,name,active) VALUES($1,$2,$3,true)", registerID, tenantID, registerName); err != nil {
		return ErrFixtureConflict
	}
	if _, err := tx.Exec(ctx, "INSERT INTO inventory_balances(product_id,tenant_id,qty_on_hand) VALUES($1,$2,100.000)", productID, tenantID); err != nil {
		return ErrFixtureConflict
	}
	if _, err := tx.Exec(ctx, "INSERT INTO inventory_movements(id,tenant_id,product_id,movement_type,delta,qty_before,qty_after,reason,reference_type,reference_id,actor_user_id) VALUES($1,$2,$3,'adjustment',100.000,0.000,100.000,'Abertura de estoque sintético','homologation_fixture',$3,$4)",
		movementID, tenantID, productID, actorID); err != nil {
		return ErrFixtureConflict
	}
	return nil
}

func expectCount(ctx context.Context, db reader, expected int, query string, args ...any) error {
	var actual int
	if err := db.QueryRow(ctx, query, args...).Scan(&actual); err != nil || actual != expected {
		return ErrFixtureConflict
	}
	return nil
}
