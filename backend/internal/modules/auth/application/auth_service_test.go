package application

import (
	"context"
	"errors"
	"sync"
	"testing"
	"time"

	"github.com/example/sistemaemgo/internal/config"
	authdomain "github.com/example/sistemaemgo/internal/modules/auth/domain"
	"github.com/example/sistemaemgo/internal/modules/common"
	"github.com/golang-jwt/jwt/v5"
	"golang.org/x/crypto/bcrypt"
)

func TestRefreshWithSubjectReturnsAuditIdentity(t *testing.T) {
	hash, err := bcrypt.GenerateFromPassword([]byte("strong-password"), bcrypt.MinCost)
	if err != nil {
		t.Fatalf("hash password: %v", err)
	}
	users := &fakeUsersRepo{
		user:     authdomain.User{ID: "user-1", Email: "admin@example.com", Name: "Admin", PasswordHash: string(hash), Active: true},
		tenantID: "tenant-1",
		roles:    []string{"admin"},
	}
	refreshStore := newFakeRefreshStore()
	svc := NewAuthService(testAuthConfig(), users, refreshStore, nil)

	loginResp, _, err := svc.Login(context.Background(), "admin@example.com", "strong-password")
	if err != nil {
		t.Fatalf("Login returned error: %v", err)
	}
	_, userID, tenantID, err := svc.RefreshWithSubject(context.Background(), loginResp.RefreshToken)
	if err != nil {
		t.Fatalf("RefreshWithSubject returned error: %v", err)
	}
	if userID != "user-1" || tenantID != "tenant-1" {
		t.Fatalf("unexpected audit identity user=%q tenant=%q", userID, tenantID)
	}
}

func TestPermissionCacheIsTenantScoped(t *testing.T) {
	users := &fakeUsersRepo{
		tenantPerms: map[string][]string{
			"user-1:tenant-a": {"audit:read"},
			"user-1:tenant-b": {"product:read"},
		},
	}
	svc := NewAuthService(testAuthConfig(), users, newFakeRefreshStore(), nil)

	a, err := svc.GetUserPermissions(context.Background(), "user-1", "tenant-a")
	if err != nil {
		t.Fatalf("tenant-a permissions: %v", err)
	}
	b, err := svc.GetUserPermissions(context.Background(), "user-1", "tenant-b")
	if err != nil {
		t.Fatalf("tenant-b permissions: %v", err)
	}
	if !a["audit:read"] || a["product:read"] {
		t.Fatalf("tenant-a permissions leaked or missing: %#v", a)
	}
	if !b["product:read"] || b["audit:read"] {
		t.Fatalf("tenant-b permissions leaked or missing: %#v", b)
	}
}

func TestPermissionsReflectRoleChangesImmediately(t *testing.T) {
	users := &fakeUsersRepo{
		tenantPerms: map[string][]string{
			"user-1:tenant-a": {"audit:read"},
		},
	}
	svc := NewAuthService(testAuthConfig(), users, newFakeRefreshStore(), nil)

	first, err := svc.GetUserPermissions(context.Background(), "user-1", "tenant-a")
	if err != nil {
		t.Fatalf("initial permissions: %v", err)
	}
	if !first["audit:read"] {
		t.Fatalf("expected initial audit permission: %#v", first)
	}

	users.tenantPerms["user-1:tenant-a"] = []string{"product:read"}
	second, err := svc.GetUserPermissions(context.Background(), "user-1", "tenant-a")
	if err != nil {
		t.Fatalf("updated permissions: %v", err)
	}
	if second["audit:read"] || !second["product:read"] {
		t.Fatalf("permission change was not immediate: %#v", second)
	}
}

func TestLoginFailsWhenTenantMappingMissing(t *testing.T) {
	hash, err := bcrypt.GenerateFromPassword([]byte("strong-password"), bcrypt.MinCost)
	if err != nil {
		t.Fatalf("hash password: %v", err)
	}
	users := &fakeUsersRepo{
		user:      authdomain.User{ID: "user-1", Email: "admin@example.com", Name: "Admin", PasswordHash: string(hash), Active: true},
		tenantErr: common.ErrForbidden,
	}
	svc := NewAuthService(testAuthConfig(), users, newFakeRefreshStore(), nil)

	_, _, err = svc.Login(context.Background(), "admin@example.com", "strong-password")
	if err != common.ErrForbidden {
		t.Fatalf("expected tenant mapping error, got %v", err)
	}
}

func TestValidateTokenChecksActiveUser(t *testing.T) {
	hash, err := bcrypt.GenerateFromPassword([]byte("strong-password"), bcrypt.MinCost)
	if err != nil {
		t.Fatalf("hash password: %v", err)
	}
	users := &fakeUsersRepo{
		user:     authdomain.User{ID: "user-1", Email: "admin@example.com", Name: "Admin", PasswordHash: string(hash), Active: true},
		tenantID: "tenant-1",
	}
	svc := NewAuthService(testAuthConfig(), users, newFakeRefreshStore(), nil)

	loginResp, _, err := svc.Login(context.Background(), "admin@example.com", "strong-password")
	if err != nil {
		t.Fatalf("Login returned error: %v", err)
	}
	userID, tenantID, err := svc.ValidateToken(context.Background(), loginResp.AccessToken)
	if err != nil {
		t.Fatalf("expected active user token to validate: %v", err)
	}
	if userID != "user-1" || tenantID != "tenant-1" {
		t.Fatalf("unexpected token subject user=%q tenant=%q", userID, tenantID)
	}

	users.user.Active = false
	_, _, err = svc.ValidateToken(context.Background(), loginResp.AccessToken)
	if err != common.ErrInactiveUser {
		t.Fatalf("expected inactive user to be rejected, got %v", err)
	}
}

func TestValidateTokenRejectsRemovedTenantMembership(t *testing.T) {
	hash, err := bcrypt.GenerateFromPassword([]byte("strong-password"), bcrypt.MinCost)
	if err != nil {
		t.Fatalf("hash password: %v", err)
	}
	allowed := true
	users := &fakeUsersRepo{
		user:          authdomain.User{ID: "user-1", Email: "admin@example.com", Name: "Admin", PasswordHash: string(hash), Active: true},
		tenantID:      "tenant-1",
		tenantAllowed: &allowed,
	}
	svc := NewAuthService(testAuthConfig(), users, newFakeRefreshStore(), nil)

	loginResp, _, err := svc.Login(context.Background(), "admin@example.com", "strong-password")
	if err != nil {
		t.Fatalf("Login returned error: %v", err)
	}

	allowed = false
	_, _, err = svc.ValidateToken(context.Background(), loginResp.AccessToken)
	if err != common.ErrForbidden {
		t.Fatalf("expected removed tenant membership to reject access token, got %v", err)
	}
}

func TestRefreshRejectsRemovedTenantMembership(t *testing.T) {
	hash, err := bcrypt.GenerateFromPassword([]byte("strong-password"), bcrypt.MinCost)
	if err != nil {
		t.Fatalf("hash password: %v", err)
	}
	allowed := true
	users := &fakeUsersRepo{
		user:          authdomain.User{ID: "user-1", Email: "admin@example.com", Name: "Admin", PasswordHash: string(hash), Active: true},
		tenantID:      "tenant-1",
		tenantAllowed: &allowed,
	}
	svc := NewAuthService(testAuthConfig(), users, newFakeRefreshStore(), nil)

	loginResp, _, err := svc.Login(context.Background(), "admin@example.com", "strong-password")
	if err != nil {
		t.Fatalf("Login returned error: %v", err)
	}

	allowed = false
	_, _, _, err = svc.RefreshWithSubject(context.Background(), loginResp.RefreshToken)
	if err != common.ErrForbidden {
		t.Fatalf("expected removed tenant membership to reject refresh, got %v", err)
	}
}

func TestRefreshChecksActiveUser(t *testing.T) {
	hash, err := bcrypt.GenerateFromPassword([]byte("strong-password"), bcrypt.MinCost)
	if err != nil {
		t.Fatalf("hash password: %v", err)
	}
	users := &fakeUsersRepo{
		user:     authdomain.User{ID: "user-1", Email: "admin@example.com", Name: "Admin", PasswordHash: string(hash), Active: true},
		tenantID: "tenant-1",
	}
	svc := NewAuthService(testAuthConfig(), users, newFakeRefreshStore(), nil)

	loginResp, _, err := svc.Login(context.Background(), "admin@example.com", "strong-password")
	if err != nil {
		t.Fatalf("Login returned error: %v", err)
	}
	users.user.Active = false

	_, _, _, err = svc.RefreshWithSubject(context.Background(), loginResp.RefreshToken)
	if err != common.ErrInactiveUser {
		t.Fatalf("expected inactive user refresh to be rejected, got %v", err)
	}
}

type fakeUsersRepo struct {
	user            authdomain.User
	tenantID        string
	tenantErr       error
	getByIDErr      error
	roles           []string
	tenantPerms     map[string][]string
	tenantAllowed   *bool
	explicitTenants map[string]bool
}

func (f *fakeUsersRepo) GetByEmail(ctx context.Context, email string) (authdomain.User, error) {
	if f.user.Email == email {
		return f.user, nil
	}
	return authdomain.User{}, common.ErrInvalidCredentials
}

func (f *fakeUsersRepo) GetByID(ctx context.Context, id string) (authdomain.User, error) {
	if f.getByIDErr != nil {
		return authdomain.User{}, f.getByIDErr
	}
	if f.user.ID == id {
		return f.user, nil
	}
	return authdomain.User{}, common.ErrNotFound
}

func (f *fakeUsersRepo) UpdateLastLogin(ctx context.Context, id string) error { return nil }

func (f *fakeUsersRepo) GetDefaultTenantID(ctx context.Context, userID string) (string, error) {
	if f.tenantErr != nil {
		return "", f.tenantErr
	}
	return f.tenantID, nil
}

func (f *fakeUsersRepo) ListUserRoles(ctx context.Context, userID string, tenantID string) ([]string, error) {
	return f.roles, nil
}

func (f *fakeUsersRepo) ListActiveTenants(_ context.Context, userID string) ([]authdomain.TenantMembership, error) {
	if userID != f.user.ID {
		return nil, common.ErrForbidden
	}
	return []authdomain.TenantMembership{{ID: f.tenantID}, {ID: "tenant-2"}}, nil
}

func (f *fakeUsersRepo) UserHasTenant(ctx context.Context, userID string, tenantID string) (bool, error) {
	if f.tenantAllowed != nil {
		return *f.tenantAllowed, nil
	}
	return tenantID == f.tenantID, nil
}

func (f *fakeUsersRepo) UserHasExplicitActiveTenant(_ context.Context, userID, tenantID string) (bool, error) {
	if userID != f.user.ID {
		return false, nil
	}
	if f.explicitTenants != nil {
		return f.explicitTenants[tenantID], nil
	}
	return tenantID == f.tenantID || tenantID == "tenant-2", nil
}

func (f *fakeUsersRepo) ListUserPermissions(ctx context.Context, userID string, tenantID string) ([]string, error) {
	return f.tenantPerms[userID+":"+tenantID], nil
}

type fakeRefreshStore struct {
	mu     sync.Mutex
	tokens map[string]SessionState
	err    error
}

func newFakeRefreshStore() *fakeRefreshStore {
	return &fakeRefreshStore{tokens: map[string]SessionState{}}
}

func (f *fakeRefreshStore) Create(_ context.Context, state SessionState, _ time.Duration) (bool, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.err != nil {
		return false, f.err
	}
	if _, ok := f.tokens[state.FamilyID]; ok {
		return false, nil
	}
	f.tokens[state.FamilyID] = state
	return true, nil
}
func (f *fakeRefreshStore) Active(_ context.Context, scope SessionScope) (bool, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.err != nil {
		return false, f.err
	}
	state, ok := f.tokens[scope.FamilyID]
	return ok && state.SessionScope == scope, nil
}
func (f *fakeRefreshStore) Transition(_ context.Context, old, next SessionState, _ time.Duration) (bool, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.err != nil {
		return false, f.err
	}
	state, ok := f.tokens[old.FamilyID]
	if !ok || state != old {
		return false, nil
	}
	f.tokens[old.FamilyID] = next
	return true, nil
}
func (f *fakeRefreshStore) Revoke(_ context.Context, state SessionState) (bool, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.err != nil {
		return false, f.err
	}
	old, ok := f.tokens[state.FamilyID]
	if !ok || old != state {
		return false, nil
	}
	delete(f.tokens, state.FamilyID)
	return true, nil
}

func testAuthConfig() config.Config {
	return config.Config{
		Env:             "test",
		JWTSecret:       "this-is-a-long-test-secret-for-auth-tests",
		JWTIssuer:       "sistemaemgo-test",
		AccessTokenTTL:  15 * time.Minute,
		RefreshTokenTTL: 24 * time.Hour,
	}
}

func TestPasswordResetInvalidatesBothAccessAndRefreshTokens(t *testing.T) {
	hash, err := bcrypt.GenerateFromPassword([]byte("strong-password"), bcrypt.MinCost)
	if err != nil {
		t.Fatal(err)
	}
	users := &fakeUsersRepo{
		user: authdomain.User{ID: "user-1", Email: "staff@example.com",
			Name: "Cashier", PasswordHash: string(hash), Active: true},
		tenantID: "tenant-1",
	}
	svc := NewAuthService(testAuthConfig(), users, newFakeRefreshStore(), nil)
	old, _, err := svc.Login(context.Background(), users.user.Email, "strong-password")
	if err != nil {
		t.Fatal(err)
	}
	if _, _, err := svc.ValidateToken(context.Background(), old.AccessToken); err != nil {
		t.Fatalf("old token should be valid before reset: %v", err)
	}
	// Equivalent to the committed transaction that changes the password and
	// bumps the user version. Both old JWT types must immediately stop working.
	users.user.AuthVersion = 1
	if _, _, err := svc.ValidateToken(context.Background(), old.AccessToken); err != common.ErrInvalidCredentials {
		t.Fatalf("old access token accepted after reset: %v", err)
	}
	if _, _, _, err := svc.RefreshWithSubject(context.Background(), old.RefreshToken); err != common.ErrInvalidCredentials {
		t.Fatalf("old refresh token accepted after reset: %v", err)
	}
	next, _, err := svc.Login(context.Background(), users.user.Email, "strong-password")
	if err != nil {
		t.Fatal(err)
	}
	if _, _, err := svc.ValidateToken(context.Background(), next.AccessToken); err != nil {
		t.Fatalf("new access token should contain new auth version: %v", err)
	}
}

func TestListActiveTenantsRequiresCurrentMembership(t *testing.T) {
	users := &fakeUsersRepo{user: authdomain.User{ID: "user-1"}, tenantID: "tenant-1"}
	store := newFakeRefreshStore()
	svc := NewAuthService(testAuthConfig(), users, store, nil)
	items, err := svc.ListActiveTenants(context.Background(), "user-1", "tenant-1")
	if err != nil || len(items) != 2 || items[0].ID != "tenant-1" || items[1].ID != "tenant-2" {
		t.Fatalf("unexpected membership list: %+v, err=%v", items, err)
	}
	items, err = svc.ListActiveTenants(context.Background(), "user-1", "unlinked")
	if err != common.ErrForbidden || len(items) != 0 {
		t.Fatalf("invalid current membership accepted: %+v, err=%v", items, err)
	}
	if len(store.tokens) != 0 {
		t.Fatal("read-only discovery issued a refresh token")
	}
}

func TestSwitchTenantCASRotatesScopeAndGeneration(t *testing.T) {
	ctx := context.Background()
	hash, err := bcrypt.GenerateFromPassword([]byte("strong-password"), bcrypt.MinCost)
	if err != nil {
		t.Fatal(err)
	}
	allowed := true
	users := &fakeUsersRepo{
		user:     authdomain.User{ID: "user-1", Email: "admin@example.com", PasswordHash: string(hash), Active: true, AuthVersion: 7},
		tenantID: "tenant-1", tenantAllowed: &allowed,
		explicitTenants: map[string]bool{"tenant-1": true, "tenant-2": true},
	}
	store := newFakeRefreshStore()
	svc := NewAuthService(testAuthConfig(), users, store, nil)
	login, _, err := svc.Login(ctx, users.user.Email, "strong-password")
	if err != nil {
		t.Fatal(err)
	}
	old, err := svc.validateRefreshToken(login.RefreshToken)
	if err != nil {
		t.Fatal(err)
	}
	result, err := svc.SwitchTenant(ctx, login.AccessToken, login.RefreshToken, "tenant-2")
	if err != nil {
		t.Fatal(err)
	}
	if result.UserID != "user-1" || result.SourceTenantID != "tenant-1" || result.DestinationTenantID != "tenant-2" {
		t.Fatalf("unexpected switch audit scope: %+v", result)
	}
	access, err := svc.validateAccessToken(ctx, result.Tokens.AccessToken)
	if err != nil || access.TenantID != "tenant-2" || access.Generation != old.Generation+1 || access.AuthVersion != 7 {
		t.Fatalf("switched access scope invalid: claims=%+v err=%v", access, err)
	}
	current := store.tokens[old.FamilyID]
	if current.TenantID != "tenant-2" || current.Generation != old.Generation+1 || current.RefreshID == old.ID {
		t.Fatalf("session store did not atomically advance: %+v", current)
	}
	if _, _, err := svc.ValidateToken(ctx, login.AccessToken); !errors.Is(err, common.ErrInvalidCredentials) {
		t.Fatalf("source access survived switch: %v", err)
	}
	if _, _, _, err := svc.RefreshWithSubject(ctx, login.RefreshToken); !errors.Is(err, ErrSessionConflict) {
		t.Fatalf("source refresh survived switch: %v", err)
	}
}

func TestSwitchTenantRejectsUnlinkedDestinationWithoutTransition(t *testing.T) {
	ctx := context.Background()
	hash, err := bcrypt.GenerateFromPassword([]byte("strong-password"), bcrypt.MinCost)
	if err != nil {
		t.Fatal(err)
	}
	allowed := true
	users := &fakeUsersRepo{
		user:     authdomain.User{ID: "user-1", Email: "admin@example.com", PasswordHash: string(hash), Active: true},
		tenantID: "tenant-1", tenantAllowed: &allowed,
		explicitTenants: map[string]bool{"tenant-1": true},
	}
	store := newFakeRefreshStore()
	svc := NewAuthService(testAuthConfig(), users, store, nil)
	login, _, err := svc.Login(ctx, users.user.Email, "strong-password")
	if err != nil {
		t.Fatal(err)
	}
	before, err := svc.validateRefreshToken(login.RefreshToken)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := svc.SwitchTenant(ctx, login.AccessToken, login.RefreshToken, "tenant-2"); !errors.Is(err, common.ErrForbidden) {
		t.Fatalf("unlinked destination accepted: %v", err)
	}
	if store.tokens[before.FamilyID] != before.sessionState() {
		t.Fatal("failed authorization changed active session")
	}
}

func TestSwitchTenantRejectsSuspendedDestinationWithoutTransition(t *testing.T) {
	ctx := context.Background()
	hash, err := bcrypt.GenerateFromPassword([]byte("strong-password"), bcrypt.MinCost)
	if err != nil {
		t.Fatal(err)
	}
	allowed := true
	users := &fakeUsersRepo{
		user:     authdomain.User{ID: "user-1", Email: "admin@example.com", PasswordHash: string(hash), Active: true},
		tenantID: "tenant-1", tenantAllowed: &allowed,
		explicitTenants: map[string]bool{"tenant-1": true, "tenant-2": false},
	}
	store := newFakeRefreshStore()
	svc := NewAuthService(testAuthConfig(), users, store, nil)
	login, _, err := svc.Login(ctx, users.user.Email, "strong-password")
	if err != nil {
		t.Fatal(err)
	}
	before, err := svc.validateRefreshToken(login.RefreshToken)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := svc.SwitchTenant(ctx, login.AccessToken, login.RefreshToken, "tenant-2"); !errors.Is(err, common.ErrForbidden) {
		t.Fatalf("suspended destination accepted: %v", err)
	}
	if store.tokens[before.FamilyID] != before.sessionState() {
		t.Fatal("suspended destination changed active session")
	}
}

func TestSwitchTenantLeavesIndependentFamilyUntouched(t *testing.T) {
	ctx := context.Background()
	hash, err := bcrypt.GenerateFromPassword([]byte("strong-password"), bcrypt.MinCost)
	if err != nil {
		t.Fatal(err)
	}
	allowed := true
	users := &fakeUsersRepo{
		user:     authdomain.User{ID: "user-1", Email: "admin@example.com", PasswordHash: string(hash), Active: true},
		tenantID: "tenant-1", tenantAllowed: &allowed,
		explicitTenants: map[string]bool{"tenant-1": true, "tenant-2": true},
	}
	store := newFakeRefreshStore()
	svc := NewAuthService(testAuthConfig(), users, store, nil)
	first, _, err := svc.Login(ctx, users.user.Email, "strong-password")
	if err != nil {
		t.Fatal(err)
	}
	independent, _, err := svc.Login(ctx, users.user.Email, "strong-password")
	if err != nil {
		t.Fatal(err)
	}
	independentClaims, err := svc.validateRefreshToken(independent.RefreshToken)
	if err != nil {
		t.Fatal(err)
	}
	before := independentClaims.sessionState()

	if _, err := svc.SwitchTenant(ctx, first.AccessToken, first.RefreshToken, "tenant-2"); err != nil {
		t.Fatal(err)
	}
	if userID, tenantID, err := svc.ValidateToken(ctx, independent.AccessToken); err != nil || userID != "user-1" || tenantID != "tenant-1" {
		t.Fatalf("independent source session was changed by switch: user=%q tenant=%q err=%v", userID, tenantID, err)
	}
	refreshed, _, _, err := svc.RefreshWithSubject(ctx, independent.RefreshToken)
	if err != nil {
		t.Fatalf("independent refresh was rejected by switch: %v", err)
	}
	claims, err := svc.validateRefreshToken(refreshed.RefreshToken)
	if err != nil || claims.FamilyID != before.FamilyID || claims.TenantID != "tenant-1" || claims.Generation != before.Generation {
		t.Fatalf("independent family scope changed: claims=%+v err=%v", claims, err)
	}
}

func TestRefreshIdentityOutagePreservesActiveSession(t *testing.T) {
	ctx := context.Background()
	hash, err := bcrypt.GenerateFromPassword([]byte("strong-password"), bcrypt.MinCost)
	if err != nil {
		t.Fatal(err)
	}
	users := &fakeUsersRepo{user: authdomain.User{ID: "user-1", Email: "admin@example.com", PasswordHash: string(hash), Active: true}, tenantID: "tenant-1"}
	store := newFakeRefreshStore()
	svc := NewAuthService(testAuthConfig(), users, store, nil)
	login, _, err := svc.Login(ctx, users.user.Email, "strong-password")
	if err != nil {
		t.Fatal(err)
	}
	claims, err := svc.validateRefreshToken(login.RefreshToken)
	if err != nil {
		t.Fatal(err)
	}
	users.getByIDErr = errors.New("database connection interrupted")
	if _, _, _, err := svc.RefreshWithSubject(ctx, login.RefreshToken); !errors.Is(err, ErrIdentityUnavailable) {
		t.Fatalf("identity outage returned %v", err)
	}
	if store.tokens[claims.FamilyID] != claims.sessionState() {
		t.Fatal("identity outage revoked or transitioned the refresh family")
	}
}

// The store is authoritative even while a bearer JWT remains cryptographically
// valid. A normal refresh does not revoke the current generation; logout does.
func TestSessionAuthIsolatedLifecycle(t *testing.T) {
	ctx := context.Background()
	hash, err := bcrypt.GenerateFromPassword([]byte("strong-password"), bcrypt.MinCost)
	if err != nil {
		t.Fatal(err)
	}
	users := &fakeUsersRepo{user: authdomain.User{ID: "user-1", Email: "admin@example.com", PasswordHash: string(hash), Active: true}, tenantID: "tenant-1"}
	store := newFakeRefreshStore()
	svc := NewAuthService(testAuthConfig(), users, store, nil)
	login := func() TokenResponse {
		resp, _, err := svc.Login(ctx, users.user.Email, "strong-password")
		if err != nil {
			t.Fatal(err)
		}
		return resp
	}
	first, other := login(), login()
	firstClaims, err := svc.validateRefreshToken(first.RefreshToken)
	if err != nil {
		t.Fatal(err)
	}
	otherClaims, err := svc.validateRefreshToken(other.RefreshToken)
	if err != nil {
		t.Fatal(err)
	}
	if firstClaims.FamilyID == otherClaims.FamilyID || firstClaims.Generation != 1 {
		t.Fatal("login did not create independent families")
	}
	next, _, _, err := svc.RefreshWithSubject(ctx, first.RefreshToken)
	if err != nil {
		t.Fatal(err)
	}
	if _, _, err := svc.ValidateToken(ctx, first.AccessToken); err != nil {
		t.Fatal("normal refresh invalidated bearer", err)
	}
	if _, _, _, err := svc.RefreshWithSubject(ctx, first.RefreshToken); err != ErrSessionConflict {
		t.Fatal("refresh replay accepted", err)
	}
	if err := svc.Logout(ctx, first.RefreshToken); err != ErrSessionConflict {
		t.Fatal("stale logout accepted", err)
	}
	if err := svc.Logout(ctx, next.RefreshToken); err != nil {
		t.Fatal(err)
	}
	for _, token := range []string{first.AccessToken, next.AccessToken} {
		if _, _, err := svc.ValidateToken(ctx, token); err != common.ErrInvalidCredentials {
			t.Fatal("revoked bearer accepted", err)
		}
	}
	if _, _, err := svc.ValidateToken(ctx, other.AccessToken); err != nil {
		t.Fatal("unrelated family revoked", err)
	}
	store.err = errors.New("backend offline")
	if _, _, err := svc.ValidateToken(ctx, other.AccessToken); err != ErrSessionUnavailable {
		t.Fatal("access did not fail closed", err)
	}
	if _, _, _, err := svc.RefreshWithSubject(ctx, other.RefreshToken); err != ErrSessionUnavailable {
		t.Fatal("refresh did not fail closed", err)
	}
	if err := svc.Logout(ctx, other.RefreshToken); err != ErrSessionUnavailable {
		t.Fatal("logout did not fail closed", err)
	}
	if _, _, err := svc.Login(ctx, users.user.Email, "strong-password"); err != ErrSessionUnavailable {
		t.Fatal("login did not fail closed", err)
	}
}

func TestSessionAuthRejectsLegacyJWT(t *testing.T) {
	ctx := context.Background()
	cfg := testAuthConfig()
	users := &fakeUsersRepo{user: authdomain.User{ID: "user-1", Active: true}, tenantID: "tenant-1"}
	svc := NewAuthService(cfg, users, newFakeRefreshStore(), nil)
	for _, kind := range []string{"access", "refresh"} {
		token, err := jwt.NewWithClaims(jwt.SigningMethodHS256, Claims{RegisteredClaims: jwt.RegisteredClaims{
			Issuer: cfg.JWTIssuer, Subject: "user-1", ID: "legacy-jti", ExpiresAt: jwt.NewNumericDate(time.Now().Add(time.Hour)),
		}, Type: kind, TenantID: "tenant-1"}).SignedString([]byte(cfg.JWTSecret))
		if err != nil {
			t.Fatal(err)
		}
		if kind == "access" {
			if _, _, err := svc.ValidateToken(ctx, token); err == nil {
				t.Fatal("legacy access accepted")
			}
		}
		if kind == "refresh" {
			if _, _, _, err := svc.RefreshWithSubject(ctx, token); err == nil {
				t.Fatal("legacy refresh accepted")
			}
		}
	}
}
