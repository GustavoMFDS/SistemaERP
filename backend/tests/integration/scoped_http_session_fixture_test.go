//go:build integration

package integration_test

import (
	"context"
	"log/slog"
	"testing"
	"time"

	"github.com/example/sistemaemgo/internal/config"
	"github.com/example/sistemaemgo/internal/modules"
	authapp "github.com/example/sistemaemgo/internal/modules/auth/application"
	authinfra "github.com/example/sistemaemgo/internal/modules/auth/infrastructure"
	"github.com/golang-jwt/jwt/v5"
	"github.com/google/uuid"
	"github.com/jackc/pgx/v5/pgxpool"
)

// Fixtures intentionally mint signed tokens for arbitrary test tenants, but
// only inside the disposable integration harness. The real middleware still
// checks membership, auth version and the active session family.
func scopedHTTPFixture(cfg config.Config, pool *pgxpool.Pool, logger *slog.Logger) (*modules.Modules, func(*testing.T, context.Context, string, string) string) {
	m := modules.New(cfg, pool, nil, logger)
	store := authinfra.NewMemorySessionStore()
	m.Auth = authapp.NewAuthService(cfg, authinfra.NewUsersRepo(pool, !cfg.IsProdLike()), store, logger)
	mint := func(t *testing.T, ctx context.Context, user, tenant string) string {
		t.Helper()
		var version int64
		if err := pool.QueryRow(ctx, "SELECT auth_version FROM users WHERE id=$1", user).Scan(&version); err != nil {
			t.Fatal(err)
		}
		state := authapp.SessionState{SessionScope: authapp.SessionScope{FamilyID: uuid.NewString(), UserID: user, TenantID: tenant, Generation: 1}, RefreshID: uuid.NewString()}
		if ok, err := store.Create(ctx, state, time.Hour); err != nil || !ok {
			t.Fatalf("seed test session: %v %v", ok, err)
		}
		token, err := jwt.NewWithClaims(jwt.SigningMethodHS256, authapp.Claims{RegisteredClaims: jwt.RegisteredClaims{
			Issuer: cfg.JWTIssuer, Subject: user, IssuedAt: jwt.NewNumericDate(time.Now()), ExpiresAt: jwt.NewNumericDate(time.Now().Add(time.Hour)),
		}, Type: "access", TenantID: tenant, AuthVersion: version, FamilyID: state.FamilyID, Generation: 1}).SignedString([]byte(cfg.JWTSecret))
		if err != nil {
			t.Fatal(err)
		}
		return token
	}
	return m, mint
}
