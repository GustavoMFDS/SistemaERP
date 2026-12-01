//go:build integration

package integration_test

import (
	"context"
	"errors"
	"fmt"
	"os"
	"sync"
	"testing"
	"time"

	"github.com/example/sistemaemgo/internal/config"
	authapp "github.com/example/sistemaemgo/internal/modules/auth/application"
	authinfra "github.com/example/sistemaemgo/internal/modules/auth/infrastructure"
	"github.com/example/sistemaemgo/internal/modules/common"
	"github.com/golang-jwt/jwt/v5"
	"github.com/google/uuid"
	"github.com/jackc/pgx/v5/pgxpool"
	"github.com/redis/go-redis/v9"
	"golang.org/x/crypto/bcrypt"
)

// This fixture creates only unique synthetic identities, never changes seed
// accounts, and runs only in the explicitly disposable integration job.
func TestSessionAuthRealRedisPostgresLifecycle(t *testing.T) {
	dsn, addr := os.Getenv("TEST_DATABASE_URL"), os.Getenv("TEST_REDIS_ADDR")
	if os.Getenv("TEST_AUTH_DISPOSABLE_DB") != "1" || dsn == "" || addr == "" {
		t.Skip("requires explicitly disposable auth database and Redis")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	db, err := pgxpool.New(ctx, dsn)
	if err != nil {
		t.Fatal("open fixture database")
	}
	defer db.Close()
	client := redis.NewClient(&redis.Options{Addr: addr, MaxRetries: -1})
	defer client.Close()
	var user, tenant string
	email := uuid.NewString() + "@example.invalid"
	password := "synthetic-auth-fixture-" + uuid.NewString()
	hash, err := bcrypt.GenerateFromPassword([]byte(password), bcrypt.MinCost)
	if err != nil {
		t.Fatal("fixture hash")
	}
	var families []string
	legacyID := uuid.NewString()
	defer func() {
		c, stop := context.WithTimeout(context.Background(), 5*time.Second)
		defer stop()
		for _, family := range families {
			if err := client.Del(c, "auth:session:v1:"+family).Err(); err != nil {
				t.Error("fixture session cleanup failed")
			}
		}
		if err := authinfra.NewRefreshTokenStore(client).Revoke(c, legacyID); err != nil {
			t.Error("legacy fixture cleanup failed")
		}
		if user != "" {
			if _, err := db.Exec(c, "DELETE FROM user_tenants WHERE user_id=$1", user); err != nil {
				t.Error("fixture membership cleanup failed")
			}
			if _, err := db.Exec(c, "DELETE FROM users WHERE id=$1", user); err != nil {
				t.Error("fixture user cleanup failed")
			}
		}
		if tenant != "" {
			if _, err := db.Exec(c, "DELETE FROM companies WHERE id=$1", tenant); err != nil {
				t.Error("fixture company cleanup failed")
			}
		}
	}()
	if err := db.QueryRow(ctx, "INSERT INTO companies(legal_name,cnpj) VALUES('Session auth CI',$1) RETURNING id::text", fmt.Sprintf("%014d", time.Now().UnixNano()%100000000000000)).Scan(&tenant); err != nil {
		t.Fatal("create synthetic company", err)
	}
	if err := db.QueryRow(ctx, "INSERT INTO users(email,name,password_hash,active) VALUES($1,'Session auth CI',$2,true) RETURNING id::text", email, string(hash)).Scan(&user); err != nil {
		t.Fatal("create synthetic user", err)
	}
	if _, err := db.Exec(ctx, "INSERT INTO user_tenants(user_id,tenant_id,active) VALUES($1,$2,true)", user, tenant); err != nil {
		t.Fatal("create synthetic membership", err)
	}
	cfg := config.Config{Env: "test", JWTIssuer: "auth-ci-" + uuid.NewString(), JWTSecret: uuid.NewString() + uuid.NewString(), AccessTokenTTL: time.Minute, RefreshTokenTTL: 2 * time.Minute}
	svc := authapp.NewAuthService(cfg, authinfra.NewUsersRepo(db, false), authinfra.NewRedisSessionStore(client), nil)
	// A genuine pre-upgrade refresh record and signed legacy JWT cannot
	// establish a session after the upgrade.
	if err := authinfra.NewRefreshTokenStore(client).Save(ctx, legacyID, user, 120); err != nil {
		t.Fatal("seed legacy refresh record", err)
	}
	for _, kind := range []string{"access", "refresh"} {
		old, err := jwt.NewWithClaims(jwt.SigningMethodHS256, authapp.Claims{RegisteredClaims: jwt.RegisteredClaims{
			Issuer: cfg.JWTIssuer, Subject: user, ID: legacyID, ExpiresAt: jwt.NewNumericDate(time.Now().Add(time.Minute)),
		}, Type: kind, TenantID: tenant}).SignedString([]byte(cfg.JWTSecret))
		if err != nil {
			t.Fatal("sign legacy fixture")
		}
		if kind == "access" {
			if _, _, err := svc.ValidateToken(ctx, old); err == nil {
				t.Fatal("legacy access accepted")
			}
		} else if _, _, _, err := svc.RefreshWithSubject(ctx, old); err == nil {
			t.Fatal("legacy refresh accepted")
		}
	}
	login := func() authapp.TokenResponse {
		t.Helper()
		resp, info, err := svc.Login(ctx, email, password)
		if err != nil || info.ID != user || info.TenantID != tenant {
			t.Fatal("synthetic login failed", err)
		}
		claims := &authapp.Claims{}
		parsed, err := jwt.ParseWithClaims(resp.RefreshToken, claims, func(*jwt.Token) (any, error) { return []byte(cfg.JWTSecret), nil }, jwt.WithValidMethods([]string{"HS256"}))
		if err != nil || !parsed.Valid || claims.FamilyID == "" || claims.Generation != 1 {
			t.Fatal("new session claims invalid")
		}
		families = append(families, claims.FamilyID)
		return resp
	}
	first, other := login(), login()
	if families[0] == families[1] {
		t.Fatal("session family reused")
	}
	checkAccess := func(token string, want bool) {
		t.Helper()
		u, co, err := svc.ValidateToken(ctx, token)
		if want && (err != nil || u != user || co != tenant) {
			t.Fatal("active bearer rejected", err)
		}
		if !want && err == nil {
			t.Fatal("revoked bearer accepted")
		}
	}
	checkAccess(first.AccessToken, true)
	checkAccess(other.AccessToken, true)
	type outcome struct {
		kind string
		resp authapp.TokenResponse
		err  error
	}
	results := make(chan outcome, 9)
	start := make(chan struct{})
	var wg sync.WaitGroup
	for range 8 {
		wg.Add(1)
		go func() {
			defer wg.Done()
			<-start
			resp, _, _, err := svc.RefreshWithSubject(ctx, first.RefreshToken)
			results <- outcome{"refresh", resp, err}
		}()
	}
	wg.Add(1)
	go func() {
		defer wg.Done()
		<-start
		results <- outcome{kind: "logout", err: svc.Logout(ctx, first.RefreshToken)}
	}()
	close(start)
	wg.Wait()
	close(results)
	wins := 0
	for r := range results {
		if r.err != nil {
			if !errors.Is(r.err, authapp.ErrSessionConflict) {
				t.Fatal("unexpected race error", r.err)
			}
			continue
		}
		wins++
		if r.kind == "refresh" {
			checkAccess(first.AccessToken, true)
			checkAccess(r.resp.AccessToken, true)
			if err := svc.Logout(ctx, r.resp.RefreshToken); err != nil {
				t.Fatal("winner logout failed", err)
			}
			checkAccess(r.resp.AccessToken, false)
		}
	}
	if wins != 1 {
		t.Fatalf("expected exactly one refresh/logout winner, got %d", wins)
	}
	checkAccess(first.AccessToken, false)
	checkAccess(other.AccessToken, true)
	if _, err := db.Exec(ctx, "UPDATE user_tenants SET active=false WHERE user_id=$1 AND tenant_id=$2", user, tenant); err != nil {
		t.Fatal("disable synthetic membership", err)
	}
	checkAccess(other.AccessToken, false)
	if _, _, _, err := svc.RefreshWithSubject(ctx, other.RefreshToken); !errors.Is(err, common.ErrForbidden) {
		t.Fatal("disabled membership refresh was not rejected", err)
	}
	if _, err := db.Exec(ctx, "UPDATE user_tenants SET active=true WHERE user_id=$1 AND tenant_id=$2", user, tenant); err != nil {
		t.Fatal("restore synthetic membership", err)
	}
	checkAccess(other.AccessToken, false)
	if _, _, _, err := svc.RefreshWithSubject(ctx, other.RefreshToken); !errors.Is(err, authapp.ErrSessionConflict) {
		t.Fatal("revoked session revived", err)
	}
	recovered := login()
	checkAccess(recovered.AccessToken, true)
	if err := svc.Logout(ctx, recovered.RefreshToken); err != nil {
		t.Fatal("recovered logout failed", err)
	}
}
