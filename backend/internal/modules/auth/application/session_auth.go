package application

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"time"

	"github.com/example/sistemaemgo/internal/modules/common"
	"github.com/golang-jwt/jwt/v5"
)

// ErrSessionConflict marks a stale but correctly signed credential. A
// competing response must not expire a newer browser cookie.
var ErrSessionConflict = errors.New("session transition conflict")

var ErrSessionUnavailable = errors.New("session backend unavailable")
var ErrInvalidTenantSwitch = errors.New("invalid tenant switch")

func randomSessionID() (string, error) {
	b := make([]byte, 32)
	if _, err := rand.Read(b); err != nil {
		return "", err
	}
	return hex.EncodeToString(b), nil
}

func (c *Claims) sessionScope() SessionScope {
	return SessionScope{FamilyID: c.FamilyID, UserID: c.Subject, TenantID: c.TenantID, Generation: c.Generation}
}

func (c *Claims) sessionState() SessionState {
	return SessionState{SessionScope: c.sessionScope(), RefreshID: c.ID}
}

// Sign both credentials before committing state so signing failure cannot
// consume the previous session. The caller must not return them before CAS.
func (s *AuthService) sessionTokens(state SessionState, version int64) (TokenResponse, time.Duration, error) {
	if !state.Valid() || !ValidSessionTTL(s.cfg.RefreshTokenTTL) || s.cfg.AccessTokenTTL < time.Second {
		return TokenResponse{}, 0, common.ErrInvalidCredentials
	}
	now := time.Now().Truncate(time.Second)
	refreshExp := now.Add(s.cfg.RefreshTokenTTL)
	accessExp := now.Add(s.cfg.AccessTokenTTL)
	if accessExp.After(refreshExp) {
		accessExp = refreshExp
	}
	sign := func(kind, id string, exp time.Time) (string, error) {
		claims := Claims{RegisteredClaims: jwt.RegisteredClaims{
			Issuer: s.cfg.JWTIssuer, Subject: state.UserID, ID: id, IssuedAt: jwt.NewNumericDate(now), ExpiresAt: jwt.NewNumericDate(exp),
		}, Type: kind, TenantID: state.TenantID, AuthVersion: version, FamilyID: state.FamilyID, Generation: state.Generation}
		return jwt.NewWithClaims(jwt.SigningMethodHS256, claims).SignedString([]byte(s.cfg.JWTSecret))
	}
	access, err := sign("access", "", accessExp)
	if err != nil {
		return TokenResponse{}, 0, err
	}
	refresh, err := sign("refresh", state.RefreshID, refreshExp)
	if err != nil {
		return TokenResponse{}, 0, err
	}
	return TokenResponse{AccessToken: access, RefreshToken: refresh, TokenType: "Bearer", ExpiresIn: int64(accessExp.Sub(now) / time.Second), RefreshExpiresIn: int64(s.cfg.RefreshTokenTTL / time.Second)}, s.cfg.RefreshTokenTTL, nil
}

func (s *AuthService) createSession(ctx context.Context, userID, tenantID string, version int64) (TokenResponse, error) {
	if s.sessions == nil {
		return TokenResponse{}, ErrSessionUnavailable
	}
	family, err := randomSessionID()
	if err != nil {
		return TokenResponse{}, err
	}
	jti, err := randomSessionID()
	if err != nil {
		return TokenResponse{}, err
	}
	state := SessionState{SessionScope: SessionScope{FamilyID: family, UserID: userID, TenantID: tenantID, Generation: 1}, RefreshID: jti}
	resp, ttl, err := s.sessionTokens(state, version)
	if err != nil {
		return TokenResponse{}, err
	}
	ok, err := s.sessions.Create(ctx, state, ttl)
	if err != nil {
		return TokenResponse{}, ErrSessionUnavailable
	}
	if !ok {
		return TokenResponse{}, ErrSessionConflict
	}
	return resp, nil
}

func (s *AuthService) refreshSession(ctx context.Context, claims *Claims) (TokenResponse, error) {
	if s.sessions == nil {
		return TokenResponse{}, ErrSessionUnavailable
	}
	old := claims.sessionState()
	if err := s.ensureTokenVersion(ctx, claims.Subject, claims.AuthVersion); err != nil {
		if errors.Is(err, ErrIdentityUnavailable) {
			return TokenResponse{}, err
		}
		// Do not permit later replay if the identity or membership is restored.
		revoked, revokeErr := s.sessions.Revoke(ctx, old)
		if revokeErr != nil {
			return TokenResponse{}, ErrSessionUnavailable
		}
		if !revoked {
			return TokenResponse{}, ErrSessionConflict
		}
		return TokenResponse{}, err
	}
	if err := s.ensureUserTenantAccess(ctx, claims.Subject, claims.TenantID); err != nil {
		if errors.Is(err, ErrIdentityUnavailable) {
			return TokenResponse{}, err
		}
		revoked, revokeErr := s.sessions.Revoke(ctx, old)
		if revokeErr != nil {
			return TokenResponse{}, ErrSessionUnavailable
		}
		if !revoked {
			return TokenResponse{}, ErrSessionConflict
		}
		return TokenResponse{}, err
	}
	next := old
	var err error
	next.RefreshID, err = randomSessionID()
	if err != nil {
		return TokenResponse{}, err
	}
	resp, ttl, err := s.sessionTokens(next, claims.AuthVersion)
	if err != nil {
		return TokenResponse{}, err
	}
	ok, err := s.sessions.Transition(ctx, old, next, ttl)
	if err != nil {
		return TokenResponse{}, ErrSessionUnavailable
	}
	if !ok {
		return TokenResponse{}, ErrSessionConflict
	}
	return resp, nil
}
