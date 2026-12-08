package infrastructure

import (
	"context"
	"errors"

	authdomain "github.com/example/sistemaemgo/internal/modules/auth/domain"
	"github.com/example/sistemaemgo/internal/modules/common"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"
	"github.com/jackc/pgx/v5/pgxpool"
)

type UsersRepo struct {
	db                  *pgxpool.Pool
	allowTenantFallback bool
}

func NewUsersRepo(db *pgxpool.Pool, allowTenantFallback bool) *UsersRepo {
	return &UsersRepo{db: db, allowTenantFallback: allowTenantFallback}
}

func (r *UsersRepo) GetByEmail(ctx context.Context, email string) (authdomain.User, error) {
	var u authdomain.User
	err := r.db.QueryRow(ctx, `SELECT id::text, COALESCE(email::text,''), name, password_hash, active, auth_version FROM users WHERE email=$1 OR username=$1`, email).
		Scan(&u.ID, &u.Email, &u.Name, &u.PasswordHash, &u.Active, &u.AuthVersion)
	if errors.Is(err, pgx.ErrNoRows) {
		return authdomain.User{}, common.ErrNotFound
	}
	return u, err
}

func (r *UsersRepo) GetByID(ctx context.Context, id string) (authdomain.User, error) {
	var u authdomain.User
	err := r.db.QueryRow(ctx, `SELECT id::text, COALESCE(email::text,''), name, password_hash, active, auth_version FROM users WHERE id=$1`, id).
		Scan(&u.ID, &u.Email, &u.Name, &u.PasswordHash, &u.Active, &u.AuthVersion)
	if errors.Is(err, pgx.ErrNoRows) {
		return authdomain.User{}, common.ErrNotFound
	}
	return u, err
}

func (r *UsersRepo) UpdateLastLogin(ctx context.Context, id string) error {
	_, err := r.db.Exec(ctx, `UPDATE users SET last_login_at=now(), updated_at=now() WHERE id=$1`, id)
	return err
}

func (r *UsersRepo) GetDefaultTenantID(ctx context.Context, userID string) (string, error) {
	var tenantID string
	err := r.db.QueryRow(ctx, `
		SELECT tenant_id::text
		FROM user_tenants
		WHERE user_id=$1 AND active=true
		ORDER BY created_at
		LIMIT 1
	`, userID).Scan(&tenantID)
	if err == nil {
		return tenantID, nil
	}
	if errors.Is(err, pgx.ErrNoRows) {
		if !r.allowTenantFallback {
			return "", common.ErrForbidden
		}
		// Never return the store fallback for a user who already has a
		// membership, even when ALL memberships are suspended. That would
		// reauthorize a deactivated employee in dev/demo mode.
		var alreadyLinked bool
		if checkErr := r.db.QueryRow(ctx,
			`SELECT EXISTS(SELECT 1 FROM user_tenants WHERE user_id=$1)`,
			userID).Scan(&alreadyLinked); checkErr != nil {
			return "", checkErr
		}
		if alreadyLinked {
			return "", common.ErrForbidden
		}
		// Legacy fallback is solely for identities predating user_tenants.
		return r.fallbackCompanyTenantID(ctx)
	}
	var pgErr *pgconn.PgError
	if errors.As(err, &pgErr) && pgErr.Code == "42P01" {
		if !r.allowTenantFallback {
			return "", common.ErrForbidden
		}
		// Legacy development/test fallback for databases that have not applied the tenant migration yet.
		return r.fallbackCompanyTenantID(ctx)
	}
	return "", err
}

func (r *UsersRepo) fallbackCompanyTenantID(ctx context.Context) (string, error) {
	var tenantID string
	err := r.db.QueryRow(ctx, `SELECT id::text FROM companies ORDER BY created_at LIMIT 1`).Scan(&tenantID)
	return tenantID, err
}

// ListActiveTenants never uses the legacy first-company fallback.
func (r *UsersRepo) ListActiveTenants(ctx context.Context, userID string) ([]authdomain.TenantMembership, error) {
	rows, err := r.db.Query(ctx, `
		SELECT c.id::text, c.legal_name, COALESCE(c.cnpj::text, '')
		FROM user_tenants ut
		JOIN companies c ON c.id=ut.tenant_id
		JOIN users u ON u.id=ut.user_id
		WHERE ut.user_id=$1 AND ut.active AND u.active
		ORDER BY c.legal_name, c.id
		LIMIT 201
	`, userID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	items := make([]authdomain.TenantMembership, 0)
	for rows.Next() {
		var item authdomain.TenantMembership
		if err := rows.Scan(&item.ID, &item.LegalName, &item.CNPJ); err != nil {
			return nil, err
		}
		items = append(items, item)
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}
	if len(items) > 200 {
		return nil, errors.New("active tenant listing exceeds supported limit")
	}
	return items, nil
}

func (r *UsersRepo) UserHasTenant(ctx context.Context, userID string, tenantID string) (bool, error) {
	var hasRequestedTenant bool
	var hasAnyTenant bool
	err := r.db.QueryRow(ctx, `
		SELECT
			EXISTS(SELECT 1 FROM user_tenants WHERE user_id=$1 AND tenant_id=$2 AND active=true),
			EXISTS(SELECT 1 FROM user_tenants WHERE user_id=$1)
	`, userID, tenantID).Scan(&hasRequestedTenant, &hasAnyTenant)
	if err == nil {
		if hasRequestedTenant {
			return true, nil
		}
		if !r.allowTenantFallback || hasAnyTenant {
			return false, nil
		}
		fallbackID, fallbackErr := r.fallbackCompanyTenantID(ctx)
		if fallbackErr != nil {
			return false, fallbackErr
		}
		return fallbackID == tenantID, nil
	}

	var pgErr *pgconn.PgError
	if errors.As(err, &pgErr) && pgErr.Code == "42P01" && r.allowTenantFallback {
		fallbackID, fallbackErr := r.fallbackCompanyTenantID(ctx)
		if fallbackErr != nil {
			return false, fallbackErr
		}
		return fallbackID == tenantID, nil
	}
	return false, err
}

// UserHasExplicitActiveTenant is authorization for an explicit company
// transition. It never applies the legacy single-company fallback.
func (r *UsersRepo) UserHasExplicitActiveTenant(ctx context.Context, userID string, tenantID string) (bool, error) {
	var active bool
	err := r.db.QueryRow(ctx, `
		SELECT EXISTS(
			SELECT 1
			FROM user_tenants ut
			JOIN users u ON u.id=ut.user_id
			WHERE ut.user_id=$1 AND ut.tenant_id=$2 AND ut.active=true AND u.active=true
		)
	`, userID, tenantID).Scan(&active)
	return active, err
}

func (r *UsersRepo) ListUserRoles(ctx context.Context, userID string, tenantID string) ([]string, error) {
	rows, err := r.db.Query(ctx, `
		SELECT r.name
		FROM user_tenant_roles ur
		JOIN roles r ON r.id = ur.role_id
		JOIN user_tenants ut ON ut.user_id=ur.user_id AND ut.tenant_id=ur.tenant_id AND ut.active=true
		WHERE ur.user_id=$1 AND ur.tenant_id=$2
		ORDER BY r.name
	`, userID, tenantID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	var roles []string
	for rows.Next() {
		var name string
		if err := rows.Scan(&name); err != nil {
			return nil, err
		}
		roles = append(roles, name)
	}
	return roles, rows.Err()
}

func (r *UsersRepo) ListUserPermissions(ctx context.Context, userID string, tenantID string) ([]string, error) {
	rows, err := r.db.Query(ctx, `
		SELECT DISTINCT p.code
		FROM user_tenant_roles ur
		JOIN role_permissions rp ON rp.role_id = ur.role_id
		JOIN permissions p ON p.id = rp.permission_id
		JOIN user_tenants ut ON ut.user_id=ur.user_id AND ut.tenant_id=ur.tenant_id AND ut.active=true
		WHERE ur.user_id=$1 AND ur.tenant_id=$2
		ORDER BY p.code
	`, userID, tenantID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	var perms []string
	for rows.Next() {
		var code string
		if err := rows.Scan(&code); err != nil {
			return nil, err
		}
		perms = append(perms, code)
	}
	return perms, rows.Err()
}
