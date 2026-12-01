package application

import (
	"context"
	"errors"
	"time"

	"log/slog"

	"github.com/example/sistemaemgo/internal/config"
	authdomain "github.com/example/sistemaemgo/internal/modules/auth/domain"
	"github.com/example/sistemaemgo/internal/modules/common"
	"github.com/golang-jwt/jwt/v5"
	"golang.org/x/crypto/bcrypt"
)

var ErrIdentityUnavailable = errors.New("identity backend unavailable")

// Use the same bcrypt cost when a login identifier has no user. A cheap
// string comparison leaks account existence through response timing.
var unknownUserPasswordHash = func() []byte {
	hash, err := bcrypt.GenerateFromPassword([]byte("timing-guard-not-a-user"), bcrypt.DefaultCost)
	if err != nil {
		panic("could not initialize login timing guard")
	}
	return hash
}()

type AuthService struct {
	cfg      config.Config
	users    UsersRepository
	sessions SessionStore
	logger   *slog.Logger
}

func NewAuthService(cfg config.Config, users UsersRepository, sessions SessionStore, logger *slog.Logger) *AuthService {
	return &AuthService{cfg: cfg, users: users, sessions: sessions, logger: logger}
}

func (s *AuthService) Login(ctx context.Context, email, password string) (TokenResponse, AuthUserInfo, error) {
	u, err := s.users.GetByEmail(ctx, email)
	if err != nil {
		// Consume comparable bcrypt work for an unknown identifier.
		_ = bcrypt.CompareHashAndPassword(unknownUserPasswordHash, []byte(password))
		if !errors.Is(err, common.ErrNotFound) && !errors.Is(err, common.ErrInvalidCredentials) {
			return TokenResponse{}, AuthUserInfo{}, ErrIdentityUnavailable
		}
		return TokenResponse{}, AuthUserInfo{}, common.ErrInvalidCredentials
	}
	if err := bcrypt.CompareHashAndPassword([]byte(u.PasswordHash), []byte(password)); err != nil {
		return TokenResponse{}, AuthUserInfo{}, common.ErrInvalidCredentials
	}
	if !u.Active {
		return TokenResponse{}, AuthUserInfo{}, common.ErrInactiveUser
	}
	_ = s.users.UpdateLastLogin(ctx, u.ID)

	tenantID, err := s.users.GetDefaultTenantID(ctx, u.ID)
	if err != nil {
		if errors.Is(err, common.ErrForbidden) {
			return TokenResponse{}, AuthUserInfo{}, err
		}
		return TokenResponse{}, AuthUserInfo{}, ErrIdentityUnavailable
	}
	if tenantID == "" {
		return TokenResponse{}, AuthUserInfo{}, common.ErrInvalidCredentials
	}

	roles, err := s.users.ListUserRoles(ctx, u.ID, tenantID)
	if err != nil {
		return TokenResponse{}, AuthUserInfo{}, ErrIdentityUnavailable
	}
	resp, err := s.createSession(ctx, u.ID, tenantID, u.AuthVersion)
	if err != nil {
		return TokenResponse{}, AuthUserInfo{}, err
	}
	return resp, AuthUserInfo{
		ID: u.ID, Email: u.Email, Name: u.Name, TenantID: tenantID, Roles: roles,
	}, nil
}

func (s *AuthService) ValidateToken(ctx context.Context, tokenStr string) (userID string, tenantID string, err error) {
	claims, err := s.validateAccessToken(ctx, tokenStr)
	if err != nil {
		return "", "", err
	}
	return claims.Subject, claims.TenantID, nil
}

func (s *AuthService) validateAccessToken(ctx context.Context, tokenStr string) (*Claims, error) {
	parsed, err := jwt.ParseWithClaims(tokenStr, &Claims{}, func(token *jwt.Token) (any, error) {
		return []byte(s.cfg.JWTSecret), nil
	}, jwt.WithValidMethods([]string{jwt.SigningMethodHS256.Alg()}), jwt.WithExpirationRequired())
	if err != nil {
		return nil, err
	}
	claims, ok := parsed.Claims.(*Claims)
	if !ok || !parsed.Valid {
		return nil, common.ErrInvalidCredentials
	}
	if claims.Issuer != s.cfg.JWTIssuer {
		return nil, common.ErrInvalidCredentials
	}
	if claims.Type != "access" {
		return nil, common.ErrInvalidCredentials
	}
	if !claims.sessionScope().Valid() {
		return nil, common.ErrInvalidCredentials
	}
	if err := s.ensureTokenVersion(ctx, claims.Subject, claims.AuthVersion); err != nil {
		return nil, err
	}
	if err := s.ensureUserTenantAccess(ctx, claims.Subject, claims.TenantID); err != nil {
		return nil, err
	}
	if s.sessions == nil {
		return nil, ErrSessionUnavailable
	}
	active, err := s.sessions.Active(ctx, claims.sessionScope())
	if err != nil {
		return nil, ErrSessionUnavailable
	}
	if !active {
		return nil, common.ErrInvalidCredentials
	}
	return claims, nil
}

func (s *AuthService) RefreshWithSubject(ctx context.Context, tokenStr string) (TokenResponse, string, string, error) {
	claims, err := s.validateRefreshToken(tokenStr)
	if err != nil {
		return TokenResponse{}, "", "", err
	}
	resp, err := s.refreshSession(ctx, claims)
	if err != nil {
		return TokenResponse{}, "", "", err
	}
	return resp, claims.Subject, claims.TenantID, nil
}

func (s *AuthService) IdentifyRefreshToken(tokenStr string) (userID string, tenantID string, err error) {
	claims, err := s.validateRefreshToken(tokenStr)
	if err != nil {
		return "", "", err
	}
	return claims.Subject, claims.TenantID, nil
}

func (s *AuthService) Logout(ctx context.Context, tokenStr string) error {
	claims, err := s.validateRefreshToken(tokenStr)
	if err != nil {
		return nil
	}
	if s.sessions == nil {
		return ErrSessionUnavailable
	}
	ok, err := s.sessions.Revoke(ctx, claims.sessionState())
	if err != nil {
		return ErrSessionUnavailable
	}
	if !ok {
		return ErrSessionConflict
	}
	return nil
}

// SwitchTenant rotates the active tenant and session generation in one
// authoritative compare-and-transition. The refresh credential must match the
// bearer session exactly; membership fallback is never accepted here.
func (s *AuthService) SwitchTenant(ctx context.Context, accessToken, refreshToken, destinationTenantID string) (TenantSwitchResult, error) {
	if destinationTenantID == "" {
		return TenantSwitchResult{}, ErrInvalidTenantSwitch
	}
	access, err := s.validateAccessToken(ctx, accessToken)
	if err != nil {
		return TenantSwitchResult{}, err
	}
	refresh, err := s.validateRefreshToken(refreshToken)
	if err != nil {
		return TenantSwitchResult{}, common.ErrInvalidCredentials
	}
	if refresh.sessionScope() != access.sessionScope() || refresh.AuthVersion != access.AuthVersion {
		return TenantSwitchResult{}, ErrSessionConflict
	}
	if destinationTenantID == access.TenantID {
		return TenantSwitchResult{}, ErrInvalidTenantSwitch
	}
	if err := s.ensureExplicitTenantAccess(ctx, access.Subject, access.TenantID); err != nil {
		return TenantSwitchResult{}, err
	}
	if err := s.ensureExplicitTenantAccess(ctx, access.Subject, destinationTenantID); err != nil {
		return TenantSwitchResult{}, err
	}
	if s.sessions == nil {
		return TenantSwitchResult{}, ErrSessionUnavailable
	}
	if refresh.Generation == ^uint64(0) {
		return TenantSwitchResult{}, ErrInvalidTenantSwitch
	}

	old := refresh.sessionState()
	next := old
	next.TenantID = destinationTenantID
	next.Generation++
	next.RefreshID, err = randomSessionID()
	if err != nil {
		return TenantSwitchResult{}, err
	}
	response, ttl, err := s.sessionTokens(next, access.AuthVersion)
	if err != nil {
		return TenantSwitchResult{}, err
	}
	// Recheck expiry at the commit boundary after identity and membership reads.
	now := time.Now()
	if access.ExpiresAt == nil || refresh.ExpiresAt == nil ||
		!access.ExpiresAt.Time.After(now) || !refresh.ExpiresAt.Time.After(now) {
		return TenantSwitchResult{}, common.ErrInvalidCredentials
	}
	ok, err := s.sessions.Transition(ctx, old, next, ttl)
	if err != nil {
		return TenantSwitchResult{}, ErrSessionUnavailable
	}
	if !ok {
		return TenantSwitchResult{}, ErrSessionConflict
	}
	return TenantSwitchResult{
		Tokens: response, UserID: access.Subject,
		SourceTenantID: access.TenantID, DestinationTenantID: destinationTenantID,
	}, nil
}

func (s *AuthService) validateRefreshToken(tokenStr string) (*Claims, error) {
	parsed, err := jwt.ParseWithClaims(tokenStr, &Claims{}, func(token *jwt.Token) (any, error) {
		return []byte(s.cfg.JWTSecret), nil
	}, jwt.WithValidMethods([]string{jwt.SigningMethodHS256.Alg()}), jwt.WithExpirationRequired())
	if err != nil {
		return nil, err
	}
	claims, ok := parsed.Claims.(*Claims)
	if !ok || !parsed.Valid {
		return nil, common.ErrInvalidCredentials
	}
	if claims.Issuer != s.cfg.JWTIssuer {
		return nil, common.ErrInvalidCredentials
	}
	if claims.Type != "refresh" {
		return nil, common.ErrInvalidCredentials
	}
	if claims.ID == "" || !claims.sessionScope().Valid() {
		return nil, common.ErrInvalidCredentials
	}
	return claims, nil
}

func (s *AuthService) GetUserPermissions(ctx context.Context, userID string, tenantID string) (map[string]bool, error) {
	perms, err := s.users.ListUserPermissions(ctx, userID, tenantID)
	if err != nil {
		return nil, ErrIdentityUnavailable
	}
	out := make(map[string]bool, len(perms))
	for _, p := range perms {
		out[p] = true
	}
	return out, nil
}

// ListActiveTenants is discovery only; it cannot issue or rotate a token.
func (s *AuthService) ListActiveTenants(ctx context.Context, userID, currentTenantID string) ([]authdomain.TenantMembership, error) {
	if userID == "" || currentTenantID == "" {
		return nil, common.ErrForbidden
	}
	if err := s.ensureUserTenantAccess(ctx, userID, currentTenantID); err != nil {
		return nil, err
	}
	items, err := s.users.ListActiveTenants(ctx, userID)
	if err != nil {
		return nil, ErrIdentityUnavailable
	}
	return items, nil
}

func (s *AuthService) GetUserInfo(ctx context.Context, userID string, tenantID string) (AuthUserInfo, error) {
	u, err := s.users.GetByID(ctx, userID)
	if err != nil {
		if errors.Is(err, common.ErrNotFound) {
			return AuthUserInfo{}, common.ErrNotFound
		}
		return AuthUserInfo{}, ErrIdentityUnavailable
	}
	if !u.Active {
		return AuthUserInfo{}, common.ErrInactiveUser
	}
	if err := s.ensureUserTenantAccess(ctx, userID, tenantID); err != nil {
		return AuthUserInfo{}, err
	}
	roles, err := s.users.ListUserRoles(ctx, userID, tenantID)
	if err != nil {
		return AuthUserInfo{}, ErrIdentityUnavailable
	}
	permissions, err := s.users.ListUserPermissions(ctx, userID, tenantID)
	if err != nil {
		return AuthUserInfo{}, ErrIdentityUnavailable
	}
	return AuthUserInfo{
		ID: u.ID, Email: u.Email, Name: u.Name, TenantID: tenantID,
		Roles: roles, Permissions: permissions,
	}, nil
}

func (s *AuthService) ensureTokenVersion(ctx context.Context, userID string, version int64) error {
	u, err := s.users.GetByID(ctx, userID)
	if err != nil {
		if errors.Is(err, common.ErrNotFound) {
			return common.ErrInvalidCredentials
		}
		return ErrIdentityUnavailable
	}
	if !u.Active {
		return common.ErrInactiveUser
	}
	if u.AuthVersion != version {
		return common.ErrInvalidCredentials
	}
	return nil
}

func (s *AuthService) ensureUserTenantAccess(ctx context.Context, userID string, tenantID string) error {
	ok, err := s.users.UserHasTenant(ctx, userID, tenantID)
	if err != nil {
		return ErrIdentityUnavailable
	}
	if !ok {
		return common.ErrForbidden
	}
	return nil
}

func (s *AuthService) ensureExplicitTenantAccess(ctx context.Context, userID, tenantID string) error {
	ok, err := s.users.UserHasExplicitActiveTenant(ctx, userID, tenantID)
	if err != nil {
		return ErrIdentityUnavailable
	}
	if !ok {
		return common.ErrForbidden
	}
	return nil
}
