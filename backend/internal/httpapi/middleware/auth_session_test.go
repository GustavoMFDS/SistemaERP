package middleware

import (
	"context"
	"errors"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	"github.com/example/sistemaemgo/internal/config"
	authapp "github.com/example/sistemaemgo/internal/modules/auth/application"
	authdomain "github.com/example/sistemaemgo/internal/modules/auth/domain"
	"github.com/golang-jwt/jwt/v5"
)

type sessionMiddlewareUsers struct{ authapp.UsersRepository }

func (sessionMiddlewareUsers) GetByID(_ context.Context, id string) (authdomain.User, error) {
	return authdomain.User{ID: id, Active: true}, nil
}
func (sessionMiddlewareUsers) UserHasTenant(context.Context, string, string) (bool, error) {
	return true, nil
}

type sessionMiddlewareStore struct {
	authapp.SessionStore
	active bool
	err    error
}

func (s sessionMiddlewareStore) Active(_ context.Context, scope authapp.SessionScope) (bool, error) {
	if scope.FamilyID != "family-fixture" || scope.UserID != "user-fixture" || scope.TenantID != "tenant-fixture" || scope.Generation != 1 {
		return false, errors.New("unexpected scope")
	}
	return s.active, s.err
}

func TestAuthJWTSessionBackendAvailability(t *testing.T) {
	cfg := config.Config{JWTIssuer: "fixture-issuer", JWTSecret: "synthetic-test-secret-for-session-middleware"}
	token, err := jwt.NewWithClaims(jwt.SigningMethodHS256, authapp.Claims{RegisteredClaims: jwt.RegisteredClaims{
		Issuer: cfg.JWTIssuer, Subject: "user-fixture", ExpiresAt: jwt.NewNumericDate(time.Now().Add(time.Minute)),
	}, Type: "access", TenantID: "tenant-fixture", FamilyID: "family-fixture", Generation: 1}).SignedString([]byte(cfg.JWTSecret))
	if err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct {
		name   string
		store  sessionMiddlewareStore
		status int
	}{
		{"active", sessionMiddlewareStore{active: true}, 204},
		{"revoked", sessionMiddlewareStore{}, 401},
		{"backend-error", sessionMiddlewareStore{err: errors.New("synthetic-secret")}, 503},
		{"backend-timeout", sessionMiddlewareStore{err: context.DeadlineExceeded}, 503},
	} {
		t.Run(tc.name, func(t *testing.T) {
			logger := slog.New(slog.NewTextHandler(io.Discard, nil))
			auth := authapp.NewAuthService(cfg, sessionMiddlewareUsers{}, tc.store, logger)
			called := false
			h := AuthJWT(cfg, auth, logger)(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				called = true
				u, ok := GetAuthUser(r.Context())
				if !ok || u.UserID != "user-fixture" || u.TenantID != "tenant-fixture" {
					t.Fatal("unexpected authenticated scope")
				}
				w.WriteHeader(204)
			}))
			req := httptest.NewRequest("POST", "/fixture", nil)
			req.Header.Set("Authorization", "Bearer "+token)
			rec := httptest.NewRecorder()
			h.ServeHTTP(rec, req)
			if rec.Code != tc.status || called != (tc.status == 204) {
				t.Fatalf("unexpected admission status=%d called=%v", rec.Code, called)
			}
		})
	}
}
