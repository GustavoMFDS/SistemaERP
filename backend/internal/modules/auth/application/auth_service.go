package application

import (
	"context"

	"log/slog"

	"github.com/example/sistemaemgo/internal/config"
	authdomain "github.com/example/sistemaemgo/internal/modules/auth/domain"
	"github.com/example/sistemaemgo/internal/modules/common"
	"github.com/golang-jwt/jwt/v5"
	"golang.org/x/crypto/bcrypt"
)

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
		return TokenResponse{}, AuthUserInfo{}, err
	}
	if tenantID == "" {
		return TokenResponse{}, AuthUserInfo{}, common.ErrInvalidCredentials
	}

	roles, _ := s.users.ListUserRoles(ctx, u.ID, tenantID)
	resp, err := s.createSession(ctx, u.ID, tenantID, u.AuthVersion)
	if err != nil {
		return TokenResponse{}, AuthUserInfo{}, err
	}
	return resp, AuthUserInfo{
		ID: u.ID, Email: u.Email, Name: u.Name, TenantID: tenantID, Roles: roles,
	}, nil
}

func (s *AuthService) ValidateToken(ctx context.Context, tokenStr string) (userID string, tenantID string, err error) {
	parsed, err := jwt.ParseWithClaims(tokenStr, &Claims{}, func(token *jwt.Token) (any, error) {
		return []byte(s.cfg.JWTSecret), nil
	}, jwt.WithValidMethods([]string{jwt.SigningMethodHS256.Alg()}), jwt.WithExpirationRequired())
	if err != nil {
		return "", "", err
	}
	claims, ok := parsed.Claims.(*Claims)
	if !ok || !parsed.Valid {
		return "", "", common.ErrInvalidCredentials
	}
	if claims.Issuer != s.cfg.JWTIssuer {
		return "", "", common.ErrInvalidCredentials
	}
	if claims.Type != "access" {
		return "", "", common.ErrInvalidCredentials
	}
	if !claims.sessionScope().Valid() {
		return "", "", common.ErrInvalidCredentials
	}
	if err := s.ensureTokenVersion(ctx, claims.Subject, claims.AuthVersion); err != nil {
		return "", "", err
	}
	if err := s.ensureUserTenantAccess(ctx, claims.Subject, claims.TenantID); err != nil {
		return "", "", err
	}
	if s.sessions == nil {
		return "", "", ErrSessionUnavailable
	}
	active, err := s.sessions.Active(ctx, claims.sessionScope())
	if err != nil {
		return "", "", ErrSessionUnavailable
	}
	if !active {
		return "", "", common.ErrInvalidCredentials
	}
	return claims.Subject, claims.TenantID, nil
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
		return nil, err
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
	return s.users.ListActiveTenants(ctx, userID)
}

func (s *AuthService) GetUserInfo(ctx context.Context, userID string, tenantID string) (AuthUserInfo, error) {
	u, err := s.users.GetByID(ctx, userID)
	if err != nil {
		return AuthUserInfo{}, common.ErrNotFound
	}
	if !u.Active {
		return AuthUserInfo{}, common.ErrInactiveUser
	}
	if err := s.ensureUserTenantAccess(ctx, userID, tenantID); err != nil {
		return AuthUserInfo{}, err
	}
	roles, err := s.users.ListUserRoles(ctx, userID, tenantID)
	if err != nil {
		return AuthUserInfo{}, err
	}
	permissions, err := s.users.ListUserPermissions(ctx, userID, tenantID)
	if err != nil {
		return AuthUserInfo{}, err
	}
	return AuthUserInfo{
		ID: u.ID, Email: u.Email, Name: u.Name, TenantID: tenantID,
		Roles: roles, Permissions: permissions,
	}, nil
}

func (s *AuthService) ensureTokenVersion(ctx context.Context, userID string, version int64) error {
	u, err := s.users.GetByID(ctx, userID)
	if err != nil {
		return common.ErrInvalidCredentials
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
		return err
	}
	if !ok {
		return common.ErrForbidden
	}
	return nil
}
