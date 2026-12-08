package homologation

import (
	"context"

	"github.com/example/sistemaemgo/internal/modules/audit"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
)

func inspectFixture(ctx context.Context, db reader, fixture fixtureIDs) (Snapshot, error) {
	var companyCount int
	if err := db.QueryRow(ctx, "SELECT count(*) FROM companies").Scan(&companyCount); err != nil || companyCount != 2 {
		return Snapshot{}, ErrFixtureConflict
	}
	var companyName, cnpj string
	if err := db.QueryRow(ctx, "SELECT legal_name, cnpj FROM companies WHERE id=$1", fixture.companyB).Scan(&companyName, &cnpj); err != nil ||
		companyName != "Esterium Homologation Synthetic Company [SYNTHETIC-2CO-01]" || cnpj != syntheticCNPJ {
		return Snapshot{}, ErrFixtureConflict
	}
	var companyA string
	if err := db.QueryRow(ctx, "SELECT id::text FROM companies WHERE id<>$1", fixture.companyB).Scan(&companyA); err != nil || companyA == "" {
		return Snapshot{}, ErrFixtureConflict
	}
	var companyALegalName, companyATradeName, companyACNPJ string
	if err := db.QueryRow(ctx, "SELECT legal_name, COALESCE(trade_name,''), cnpj FROM companies WHERE id=$1", companyA).
		Scan(&companyALegalName, &companyATradeName, &companyACNPJ); err != nil ||
		homologationBaseProfile(companyALegalName, companyATradeName, companyACNPJ) == "" {
		return Snapshot{}, ErrFixtureConflict
	}
	baseProfile := homologationBaseProfile(companyALegalName, companyATradeName, companyACNPJ)
	var activeAdmin bool
	if err := db.QueryRow(ctx, "SELECT EXISTS(SELECT 1 FROM user_tenants ut JOIN users u ON u.id=ut.user_id JOIN user_tenant_roles utr ON utr.user_id=ut.user_id AND utr.tenant_id=ut.tenant_id JOIN roles r ON r.id=utr.role_id WHERE ut.tenant_id=$1 AND ut.active AND u.active AND r.name='admin')", companyA).Scan(&activeAdmin); err != nil || !activeAdmin {
		return Snapshot{}, ErrFixtureConflict
	}
	if baseProfile == baseProfileLegacyLab {
		var identifiedLegacyAdmin bool
		if err := db.QueryRow(ctx, "SELECT EXISTS(SELECT 1 FROM user_tenants ut JOIN users u ON u.id=ut.user_id JOIN user_tenant_roles utr ON utr.user_id=ut.user_id AND utr.tenant_id=ut.tenant_id JOIN roles r ON r.id=utr.role_id WHERE ut.tenant_id=$1 AND ut.active AND u.active AND u.email=$2 AND r.name='admin')", companyA, legacyLabAdminEmail).Scan(&identifiedLegacyAdmin); err != nil || !identifiedLegacyAdmin {
			return Snapshot{}, ErrFixtureConflict
		}
	}
	if err := expectCount(ctx, db, 1, "SELECT count(*) FROM audit_logs WHERE tenant_id=$1 AND action='homologation.synthetic.provision' AND resource_type='homologation_fixture' AND resource_id=$1", fixture.companyB); err != nil {
		return Snapshot{}, err
	}
	if baseProfile == baseProfileLegacyLab {
		if err := expectCount(ctx, db, 1, "SELECT count(*) FROM audit_logs WHERE tenant_id=$1 AND action='homologation.synthetic.base.adopt' AND resource_type='homologation_base_company' AND resource_id=$1 AND metadata->>'fixture_key'=$2 AND metadata->>'fixture_company_id'=$3 AND metadata->>'base_identity_profile'=$4",
			companyA, FixtureKey, fixture.companyB, baseProfileLegacyLab); err != nil {
			return Snapshot{}, err
		}
	}
	if err := expectCount(ctx, db, 1, "SELECT count(*) FROM users WHERE id=$1 AND email='homologation.shared@esterium.invalid' AND username='homologation.shared' AND name='Usuário Sintético Compartilhado' AND active", fixture.sharedUser); err != nil {
		return Snapshot{}, err
	}
	if err := expectCount(ctx, db, 1, "SELECT count(*) FROM users WHERE id=$1 AND email='homologation.first@esterium.invalid' AND username='homologation.first' AND name='Usuário Sintético Empresa A' AND active", fixture.firstUser); err != nil {
		return Snapshot{}, err
	}
	if err := expectCount(ctx, db, 3, "SELECT count(*) FROM user_tenants WHERE (user_id=$1 AND tenant_id IN ($2,$3)) OR (user_id=$4 AND tenant_id=$2)",
		fixture.sharedUser, companyA, fixture.companyB, fixture.firstUser); err != nil {
		return Snapshot{}, err
	}
	if err := expectCount(ctx, db, 0, "SELECT count(*) FROM user_tenants WHERE user_id=$1 AND tenant_id=$2", fixture.firstUser, fixture.companyB); err != nil {
		return Snapshot{}, err
	}
	if err := expectCount(ctx, db, 1, "SELECT count(*) FROM user_tenants WHERE user_id=$1 AND tenant_id=$2 AND active", fixture.sharedUser, companyA); err != nil {
		return Snapshot{}, err
	}
	if err := expectCount(ctx, db, 1, "SELECT count(*) FROM user_tenants WHERE user_id=$1 AND tenant_id=$2 AND active", fixture.firstUser, companyA); err != nil {
		return Snapshot{}, err
	}
	if err := roleCount(ctx, db, fixture.sharedUser, companyA, 1, 1, 0); err != nil {
		return Snapshot{}, err
	}
	if err := roleCount(ctx, db, fixture.firstUser, companyA, 1, 0, 1); err != nil {
		return Snapshot{}, err
	}
	var sharedBActive bool
	if err := db.QueryRow(ctx, "SELECT active FROM user_tenants WHERE user_id=$1 AND tenant_id=$2", fixture.sharedUser, fixture.companyB).Scan(&sharedBActive); err != nil {
		return Snapshot{}, ErrFixtureConflict
	}
	var totalRoles, managerRoles, cashierRoles int
	if err := db.QueryRow(ctx, "SELECT count(*), count(*) FILTER (WHERE r.name='manager'), count(*) FILTER (WHERE r.name='cashier') FROM user_tenant_roles ur JOIN roles r ON r.id=ur.role_id WHERE ur.user_id=$1 AND ur.tenant_id=$2",
		fixture.sharedUser, fixture.companyB).Scan(&totalRoles, &managerRoles, &cashierRoles); err != nil {
		return Snapshot{}, ErrFixtureConflict
	}
	var membership MembershipState
	switch {
	case sharedBActive && totalRoles == 1 && cashierRoles == 1 && managerRoles == 0:
		membership = StateActive
	case !sharedBActive && totalRoles == 1 && cashierRoles == 1 && managerRoles == 0:
		membership = StateSuspended
	case !sharedBActive && totalRoles == 0:
		membership = StateRevoked
	default:
		return Snapshot{}, ErrFixtureConflict
	}
	expectedScopedRoles := 4
	if membership == StateRevoked {
		expectedScopedRoles--
	}
	var users, memberships, scopedRoles, legacyRoles int
	if err := db.QueryRow(ctx, "SELECT (SELECT count(*) FROM users), (SELECT count(*) FROM user_tenants), (SELECT count(*) FROM user_tenant_roles), (SELECT count(*) FROM user_roles)").
		Scan(&users, &memberships, &scopedRoles, &legacyRoles); err != nil ||
		users != 3 || memberships != 4 || scopedRoles != expectedScopedRoles || legacyRoles != 1 {
		return Snapshot{}, ErrFixtureConflict
	}
	if err := expectCount(ctx, db, 0, "SELECT count(*) FROM user_roles WHERE user_id IN ($1,$2)", fixture.sharedUser, fixture.firstUser); err != nil {
		return Snapshot{}, err
	}
	if err := checkFixtureBusinessRows(ctx, db, fixture); err != nil {
		return Snapshot{}, err
	}
	allowed := map[string]struct{}{
		"categories": {}, "products": {}, "customers": {}, "cash_registers": {},
		"inventory_balances": {}, "inventory_movements": {},
	}
	if err := ensureTenantTablesEmpty(ctx, db, allowed); err != nil {
		return Snapshot{}, ErrFixtureConflict
	}
	return Snapshot{Membership: membership, CompanyCount: companyCount}, nil
}

func roleCount(ctx context.Context, db reader, userID, tenantID string, total, manager, cashier int) error {
	var gotTotal, gotManager, gotCashier int
	err := db.QueryRow(ctx, "SELECT count(*), count(*) FILTER (WHERE r.name='manager'), count(*) FILTER (WHERE r.name='cashier') FROM user_tenant_roles ur JOIN roles r ON r.id=ur.role_id WHERE ur.user_id=$1 AND ur.tenant_id=$2",
		userID, tenantID).Scan(&gotTotal, &gotManager, &gotCashier)
	if err != nil || gotTotal != total || gotManager != manager || gotCashier != cashier {
		return ErrFixtureConflict
	}
	return nil
}

func checkFixtureBusinessRows(ctx context.Context, db reader, fixture fixtureIDs) error {
	for _, table := range []string{"categories", "products", "customers", "cash_registers", "inventory_balances", "inventory_movements"} {
		if err := expectCount(ctx, db, 2, "SELECT count(*) FROM "+table); err != nil {
			return err
		}
	}
	if err := expectCount(ctx, db, 2, "SELECT count(*) FROM categories WHERE (id=$1 AND tenant_id=(SELECT id FROM companies WHERE id<>$3) AND name='Categoria Sintética A') OR (id=$2 AND tenant_id=$3 AND name='Categoria Sintética B')",
		fixture.categoryA, fixture.categoryB, fixture.companyB); err != nil {
		return err
	}
	if err := expectCount(ctx, db, 2, "SELECT count(*) FROM products WHERE (id=$1 AND tenant_id=(SELECT id FROM companies WHERE id<>$3) AND sku='SYNTHETIC-A-001' AND name='Produto Sintético A') OR (id=$2 AND tenant_id=$3 AND sku='SYNTHETIC-B-001' AND name='Produto Sintético B')",
		fixture.productA, fixture.productB, fixture.companyB); err != nil {
		return err
	}
	if err := expectCount(ctx, db, 2, "SELECT count(*) FROM customers WHERE (id=$1 AND tenant_id=(SELECT id FROM companies WHERE id<>$3) AND name='Cliente Sintético A') OR (id=$2 AND tenant_id=$3 AND name='Cliente Sintético B')",
		fixture.customerA, fixture.customerB, fixture.companyB); err != nil {
		return err
	}
	if err := expectCount(ctx, db, 2, "SELECT count(*) FROM cash_registers WHERE (id=$1 AND tenant_id=(SELECT id FROM companies WHERE id<>$3) AND name='Caixa Sintético A') OR (id=$2 AND tenant_id=$3 AND name='Caixa Sintético B')",
		fixture.registerA, fixture.registerB, fixture.companyB); err != nil {
		return err
	}
	if err := expectCount(ctx, db, 2, "SELECT count(*) FROM inventory_balances WHERE ((product_id=$1 AND tenant_id=(SELECT id FROM companies WHERE id<>$3)) OR (product_id=$2 AND tenant_id=$3)) AND qty_on_hand>=0",
		fixture.productA, fixture.productB, fixture.companyB); err != nil {
		return err
	}
	if err := expectCount(ctx, db, 2, "SELECT count(*) FROM inventory_movements WHERE ((id=$1 AND tenant_id=(SELECT id FROM companies WHERE id<>$3)) OR (id=$2 AND tenant_id=$3)) AND movement_type='adjustment' AND reference_type='homologation_fixture'",
		fixture.movementA, fixture.movementB, fixture.companyB); err != nil {
		return err
	}
	return nil
}

func ChangeMembership(ctx context.Context, pool *pgxpool.Pool, action Action) (Snapshot, error) {
	if pool == nil || (action != ActionSuspend && action != ActionActivate && action != ActionRevoke) {
		return Snapshot{}, ErrUnsafeState
	}
	tx, err := pool.BeginTx(ctx, pgx.TxOptions{IsoLevel: pgx.ReadCommitted})
	if err != nil {
		return Snapshot{}, ErrUnsafeState
	}
	defer func() { _ = tx.Rollback(ctx) }()
	if _, err := tx.Exec(ctx, "SELECT pg_advisory_xact_lock(7316642048912754301)"); err != nil {
		return Snapshot{}, ErrUnsafeState
	}
	if err := lockFixtureTables(ctx, tx); err != nil {
		return Snapshot{}, err
	}
	fixture := ids()
	if err := tx.QueryRow(ctx, "SELECT id FROM companies WHERE id=$1 FOR UPDATE", fixture.companyB).Scan(new(string)); err != nil {
		return Snapshot{}, ErrFixtureConflict
	}
	var openCash bool
	if err := tx.QueryRow(ctx, "SELECT EXISTS(SELECT 1 FROM cash_sessions WHERE tenant_id=$1 AND opened_by_user_id=$2 AND status='open')",
		fixture.companyB, fixture.sharedUser).Scan(&openCash); err != nil {
		return Snapshot{}, ErrUnsafeState
	}
	if err := validateCashSessionBeforeMembershipChange(action, openCash); err != nil {
		return Snapshot{}, err
	}
	state, err := inspectDB(ctx, tx)
	if err != nil || state.Membership == StateNotProvisioned {
		return Snapshot{}, ErrFixtureConflict
	}
	if err := validateMembershipTransition(action, state.Membership); err != nil {
		return Snapshot{}, err
	}
	if action == ActionSuspend && state.Membership == StateActive {
		if err := recordMembershipAudit(ctx, tx, fixture, action); err != nil {
			return Snapshot{}, ErrFixtureConflict
		}
		if _, err := tx.Exec(ctx, "UPDATE user_tenants SET active=false WHERE user_id=$1 AND tenant_id=$2", fixture.sharedUser, fixture.companyB); err != nil {
			return Snapshot{}, ErrFixtureConflict
		}
	}
	if action == ActionRevoke && state.Membership != StateRevoked {
		if err := recordMembershipAudit(ctx, tx, fixture, action); err != nil {
			return Snapshot{}, ErrFixtureConflict
		}
		if _, err := tx.Exec(ctx, "UPDATE user_tenants SET active=false WHERE user_id=$1 AND tenant_id=$2", fixture.sharedUser, fixture.companyB); err != nil {
			return Snapshot{}, ErrFixtureConflict
		}
		if _, err := tx.Exec(ctx, "DELETE FROM user_tenant_roles WHERE user_id=$1 AND tenant_id=$2", fixture.sharedUser, fixture.companyB); err != nil {
			return Snapshot{}, ErrFixtureConflict
		}
	}
	if action == ActionActivate && state.Membership != StateActive {
		if _, err := tx.Exec(ctx, "UPDATE user_tenants SET active=true WHERE user_id=$1 AND tenant_id=$2", fixture.sharedUser, fixture.companyB); err != nil {
			return Snapshot{}, ErrFixtureConflict
		}
		if err := recordMembershipAudit(ctx, tx, fixture, action); err != nil {
			return Snapshot{}, ErrFixtureConflict
		}
	}
	next, err := inspectDB(ctx, tx)
	if err != nil {
		return Snapshot{}, err
	}
	if err := tx.Commit(ctx); err != nil {
		return Snapshot{}, ErrCommitUnconfirmed
	}
	return next, nil
}

func validateMembershipTransition(action Action, state MembershipState) error {
	if action == ActionActivate && state == StateRevoked {
		return ErrMembershipRevoked
	}
	if action == ActionSuspend && state == StateRevoked {
		return ErrFixtureConflict
	}
	return nil
}

func validateCashSessionBeforeMembershipChange(action Action, openCash bool) error {
	if openCash && (action == ActionSuspend || action == ActionRevoke) {
		return ErrOpenCash
	}
	return nil
}

func recordMembershipAudit(ctx context.Context, tx pgx.Tx, fixture fixtureIDs, action Action) error {
	return audit.New(nil, nil).RecordTx(ctx, tx, audit.Event{
		TenantID: fixture.companyB, ActorUserID: fixture.sharedUser,
		Action:       "homologation.synthetic.membership." + string(action),
		ResourceType: "homologation_fixture", ResourceID: fixture.companyB,
		Metadata: map[string]any{"fixture_key": FixtureKey, "membership": "shared-company-b"},
	})
}
