//go:build integration

package integration_test

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"os"
	"slices"
	"sync"
	"testing"
	"time"

	"github.com/example/sistemaemgo/internal/config"
	"github.com/example/sistemaemgo/internal/httpapi"
	"github.com/example/sistemaemgo/internal/modules"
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
	var user, singleTenantUser, tenant, destinationTenant string
	var roleIDs []string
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
		for _, roleID := range roleIDs {
			if _, err := db.Exec(c, "DELETE FROM roles WHERE id=$1", roleID); err != nil {
				t.Error("fixture role cleanup failed")
			}
		}
		if user != "" {
			if _, err := db.Exec(c, "DELETE FROM user_tenants WHERE user_id=$1", user); err != nil {
				t.Error("fixture membership cleanup failed")
			}
			if _, err := db.Exec(c, "DELETE FROM users WHERE id=$1", user); err != nil {
				t.Error("fixture user cleanup failed")
			}
		}
		if singleTenantUser != "" {
			if _, err := db.Exec(c, "DELETE FROM user_tenants WHERE user_id=$1", singleTenantUser); err != nil {
				t.Error("single-tenant fixture membership cleanup failed")
			}
			if _, err := db.Exec(c, "DELETE FROM users WHERE id=$1", singleTenantUser); err != nil {
				t.Error("single-tenant fixture user cleanup failed")
			}
		}
		if tenant != "" {
			if _, err := db.Exec(c, "DELETE FROM companies WHERE id=$1", tenant); err != nil {
				t.Error("fixture company cleanup failed")
			}
		}
		if destinationTenant != "" {
			if _, err := db.Exec(c, "DELETE FROM companies WHERE id=$1", destinationTenant); err != nil {
				t.Error("destination company cleanup failed")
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
	if err := db.QueryRow(ctx, "INSERT INTO companies(legal_name,cnpj) VALUES('Session switch CI',$1) RETURNING id::text", fmt.Sprintf("%014d", (time.Now().UnixNano()+1)%100000000000000)).Scan(&destinationTenant); err != nil {
		t.Fatal("create synthetic destination company", err)
	}
	if _, err := db.Exec(ctx, "INSERT INTO user_tenants(user_id,tenant_id,active) VALUES($1,$2,true)", user, destinationTenant); err != nil {
		t.Fatal("create synthetic destination membership", err)
	}
	sourceRoleName := "Session auth source " + uuid.NewString()
	destinationRoleName := "Session auth destination " + uuid.NewString()
	for _, binding := range []struct {
		roleName   string
		tenantID   string
		permission string
	}{
		{roleName: sourceRoleName, tenantID: tenant, permission: "sale:write"},
		{roleName: destinationRoleName, tenantID: destinationTenant, permission: "invoice:read"},
	} {
		var roleID, permissionID string
		if err := db.QueryRow(ctx, "INSERT INTO roles(name,description) VALUES($1,'auth integration fixture') RETURNING id::text", binding.roleName).Scan(&roleID); err != nil {
			t.Fatal("create synthetic role", err)
		}
		roleIDs = append(roleIDs, roleID)
		if err := db.QueryRow(ctx, "SELECT id::text FROM permissions WHERE code=$1", binding.permission).Scan(&permissionID); err != nil {
			t.Fatalf("find seeded permission %s: %v", binding.permission, err)
		}
		if _, err := db.Exec(ctx, "INSERT INTO role_permissions(role_id,permission_id) VALUES($1,$2)", roleID, permissionID); err != nil {
			t.Fatal("assign synthetic role permission", err)
		}
		if _, err := db.Exec(ctx, "INSERT INTO user_tenant_roles(user_id,tenant_id,role_id) VALUES($1,$2,$3)", user, binding.tenantID, roleID); err != nil {
			t.Fatal("assign tenant-scoped role", err)
		}
	}
	singleTenantEmail := uuid.NewString() + "@example.invalid"
	if err := db.QueryRow(ctx, "INSERT INTO users(email,name,password_hash,active) VALUES($1,'Single tenant CI',$2,true) RETURNING id::text", singleTenantEmail, string(hash)).Scan(&singleTenantUser); err != nil {
		t.Fatal("create single-tenant synthetic user", err)
	}
	if _, err := db.Exec(ctx, "INSERT INTO user_tenants(user_id,tenant_id,active) VALUES($1,$2,true)", singleTenantUser, tenant); err != nil {
		t.Fatal("create single-tenant membership", err)
	}
	cfg := config.Config{
		Env: "test", JWTIssuer: "auth-ci-" + uuid.NewString(), JWTSecret: uuid.NewString() + uuid.NewString(),
		AccessTokenTTL: time.Minute, RefreshTokenTTL: 2 * time.Minute,
		CORSAllowedOrigins: []string{"http://127.0.0.1:5189"},
		RateLimitLogin:     100, RateLimitLoginID: 100, RateLimitLoginIPID: 100,
		RateLimitRefresh: 100, RateLimitLogout: 100, RateLimitTenantSwitch: 100,
	}
	logger := slog.New(slog.NewTextHandler(io.Discard, nil))
	mods := modules.New(cfg, db, client, logger)
	svc := mods.Auth
	api := httpapi.NewRouter(cfg, mods, logger)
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
	toSwitch := login()
	switched, err := svc.SwitchTenant(ctx, toSwitch.AccessToken, toSwitch.RefreshToken, destinationTenant)
	if err != nil || switched.UserID != user || switched.SourceTenantID != tenant || switched.DestinationTenantID != destinationTenant {
		t.Fatal("explicit tenant switch failed", err)
	}
	if nextUser, nextTenant, err := svc.ValidateToken(ctx, switched.Tokens.AccessToken); err != nil || nextUser != user || nextTenant != destinationTenant {
		t.Fatal("switched bearer did not carry destination scope", err)
	}
	if _, _, err := svc.ValidateToken(ctx, toSwitch.AccessToken); !errors.Is(err, common.ErrInvalidCredentials) {
		t.Fatal("source tenant bearer remained active after switch", err)
	}
	if _, _, _, err := svc.RefreshWithSubject(ctx, toSwitch.RefreshToken); !errors.Is(err, authapp.ErrSessionConflict) {
		t.Fatal("source refresh remained active after switch", err)
	}
	if err := svc.Logout(ctx, switched.Tokens.RefreshToken); err != nil {
		t.Fatal("switched session logout failed", err)
	}

	// Exercise the public HTTP contract against the same disposable PostgreSQL
	// and Redis fixture: cookie rotation, trusted origin, tenant discovery,
	// explicit membership enforcement, stale bearer rejection and independent
	// session preservation across a switch and return.
	type httpSession struct {
		access string
		cookie *http.Cookie
	}
	callAPI := func(method, path, body, access string, cookie *http.Cookie) *httptest.ResponseRecorder {
		t.Helper()
		var content io.Reader
		if body != "" {
			content = bytes.NewBufferString(body)
		}
		req := httptest.NewRequest(method, path, content)
		req.Header.Set("Origin", "http://127.0.0.1:5189")
		if body != "" {
			req.Header.Set("Content-Type", "application/json")
		}
		if access != "" {
			req.Header.Set("Authorization", "Bearer "+access)
		}
		if cookie != nil {
			req.AddCookie(cookie)
		}
		rec := httptest.NewRecorder()
		api.ServeHTTP(rec, req)
		return rec
	}
	loginHTTP := func(email string) httpSession {
		t.Helper()
		body, err := json.Marshal(map[string]string{"email": email, "password": password})
		if err != nil {
			t.Fatal("encode HTTP login", err)
		}
		rec := callAPI(http.MethodPost, "/api/v1/auth/login", string(body), "", nil)
		if rec.Code != http.StatusOK {
			t.Fatalf("HTTP login status=%d body=%s", rec.Code, rec.Body.String())
		}
		var response struct {
			Token struct {
				AccessToken string `json:"access_token"`
			} `json:"token"`
		}
		if err := json.Unmarshal(rec.Body.Bytes(), &response); err != nil || response.Token.AccessToken == "" {
			t.Fatal("HTTP login omitted access token", err)
		}
		cookies := rec.Result().Cookies()
		if len(cookies) != 1 || !cookies[0].HttpOnly || cookies[0].Value == "" {
			t.Fatalf("HTTP login did not issue an HttpOnly refresh cookie: %#v", cookies)
		}
		claims := &authapp.Claims{}
		parsed, err := jwt.ParseWithClaims(cookies[0].Value, claims, func(*jwt.Token) (any, error) { return []byte(cfg.JWTSecret), nil }, jwt.WithValidMethods([]string{"HS256"}))
		if err != nil || !parsed.Valid || claims.FamilyID == "" {
			t.Fatal("HTTP login refresh claims invalid", err)
		}
		families = append(families, claims.FamilyID)
		return httpSession{access: response.Token.AccessToken, cookie: cookies[0]}
	}
	switchHTTP := func(session httpSession, target string) httpSession {
		t.Helper()
		body, err := json.Marshal(map[string]string{"target_tenant_id": target})
		if err != nil {
			t.Fatal("encode tenant switch", err)
		}
		rec := callAPI(http.MethodPost, "/api/v1/auth/switch-tenant", string(body), session.access, session.cookie)
		if rec.Code != http.StatusOK {
			t.Fatalf("HTTP switch to %s status=%d body=%s", target, rec.Code, rec.Body.String())
		}
		var response struct {
			AccessToken string `json:"access_token"`
			TenantID    string `json:"tenant_id"`
			Refresh     string `json:"refresh_token"`
		}
		if err := json.Unmarshal(rec.Body.Bytes(), &response); err != nil || response.AccessToken == "" || response.TenantID != target || response.Refresh != "" {
			t.Fatalf("HTTP switch response scope/privacy invalid: %+v err=%v", response, err)
		}
		cookies := rec.Result().Cookies()
		if len(cookies) != 1 || !cookies[0].HttpOnly || cookies[0].Value == session.cookie.Value {
			t.Fatalf("HTTP switch did not rotate HttpOnly refresh cookie: %#v", cookies)
		}
		return httpSession{access: response.AccessToken, cookie: cookies[0]}
	}
	type userContext struct {
		TenantID    string   `json:"tenant_id"`
		Roles       []string `json:"roles"`
		Permissions []string `json:"permissions"`
	}
	readMe := func(access string) (int, userContext) {
		t.Helper()
		rec := callAPI(http.MethodGet, "/api/v1/auth/me", "", access, nil)
		var me userContext
		_ = json.Unmarshal(rec.Body.Bytes(), &me)
		return rec.Code, me
	}
	assertTenantContext := func(access, wantTenant, wantRole, wantPermission, forbiddenPermission string) {
		t.Helper()
		status, me := readMe(access)
		if status != http.StatusOK || me.TenantID != wantTenant || !slices.Contains(me.Roles, wantRole) || !slices.Contains(me.Permissions, wantPermission) || slices.Contains(me.Permissions, forbiddenPermission) {
			t.Fatalf("/auth/me context mismatch: status=%d context=%+v want tenant=%q role=%q permission=%q without=%q", status, me, wantTenant, wantRole, wantPermission, forbiddenPermission)
		}
	}
	primary, independent := loginHTTP(email), loginHTTP(email)
	single := loginHTTP(singleTenantEmail)
	assertTenantContext(primary.access, tenant, sourceRoleName, "sale:write", "invoice:read")
	tenantsResponse := callAPI(http.MethodGet, "/api/v1/auth/tenants", "", single.access, nil)
	var tenantList struct {
		Items []struct {
			ID string `json:"id"`
		} `json:"items"`
	}
	if tenantsResponse.Code != http.StatusOK || json.Unmarshal(tenantsResponse.Body.Bytes(), &tenantList) != nil || len(tenantList.Items) != 1 || tenantList.Items[0].ID != tenant {
		t.Fatalf("single-company user received unexpected tenant list: status=%d body=%s", tenantsResponse.Code, tenantsResponse.Body.String())
	}
	if denied := callAPI(http.MethodPost, "/api/v1/auth/switch-tenant", fmt.Sprintf(`{"target_tenant_id":%q}`, destinationTenant), single.access, single.cookie); denied.Code != http.StatusForbidden || len(denied.Result().Cookies()) != 0 {
		t.Fatalf("single-company user switch status=%d cookies=%v body=%s", denied.Code, denied.Result().Cookies(), denied.Body.String())
	}
	primarySourceAccess := primary.access
	primary = switchHTTP(primary, destinationTenant)
	assertTenantContext(primary.access, destinationTenant, destinationRoleName, "invoice:read", "sale:write")
	if status, _ := readMe(primarySourceAccess); status != http.StatusUnauthorized {
		t.Fatalf("pre-switch HTTP bearer status=%d, want 401", status)
	}
	if _, err := db.Exec(ctx, `
		DELETE FROM role_permissions
		WHERE role_id=(SELECT id FROM roles WHERE name=$1)
		  AND permission_id=(SELECT id FROM permissions WHERE code='sale:write')
	`, sourceRoleName); err != nil {
		t.Fatal("revoke source permission", err)
	}
	if _, err := db.Exec(ctx, `
		INSERT INTO role_permissions(role_id,permission_id)
		SELECT r.id,p.id FROM roles r CROSS JOIN permissions p
		WHERE r.name=$1 AND p.code='sale:read'
	`, sourceRoleName); err != nil {
		t.Fatal("grant updated source permission", err)
	}
	assertTenantContext(independent.access, tenant, sourceRoleName, "sale:read", "invoice:read")
	sourceForBlockedSwitch := switchHTTP(primary, tenant)
	primary = sourceForBlockedSwitch
	assertTenantContext(primary.access, tenant, sourceRoleName, "sale:read", "invoice:read")
	if _, err := db.Exec(ctx, "UPDATE user_tenants SET active=false WHERE user_id=$1 AND tenant_id=$2", user, destinationTenant); err != nil {
		t.Fatal("suspend destination membership", err)
	}
	if denied := callAPI(http.MethodPost, "/api/v1/auth/switch-tenant", fmt.Sprintf(`{"target_tenant_id":%q}`, destinationTenant), primary.access, primary.cookie); denied.Code != http.StatusForbidden || len(denied.Result().Cookies()) != 0 {
		t.Fatalf("suspended destination switch status=%d cookies=%v body=%s", denied.Code, denied.Result().Cookies(), denied.Body.String())
	}
	if _, err := db.Exec(ctx, "UPDATE user_tenants SET active=true WHERE user_id=$1 AND tenant_id=$2", user, destinationTenant); err != nil {
		t.Fatal("restore destination membership", err)
	}
	assertTenantContext(primary.access, tenant, sourceRoleName, "sale:read", "invoice:read")
	primary = switchHTTP(primary, destinationTenant)
	assertTenantContext(primary.access, destinationTenant, destinationRoleName, "invoice:read", "sale:write")
	primary = switchHTTP(primary, tenant)
	assertTenantContext(primary.access, tenant, sourceRoleName, "sale:read", "invoice:read")
}
