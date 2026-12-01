package middleware

import (
	"context"
	"errors"
	"log/slog"
	"net/http"
	"strings"

	"github.com/example/sistemaemgo/internal/config"
	authapp "github.com/example/sistemaemgo/internal/modules/auth/application"
	"github.com/go-chi/chi/v5/middleware"
)

type ctxUserKey string

type AuthUser struct {
	UserID   string
	TenantID string
}

const userKey ctxUserKey = "auth_user"

func AuthJWT(cfg config.Config, auth *authapp.AuthService, logger *slog.Logger) func(http.Handler) http.Handler {
	return func(next http.Handler) http.Handler {
		fn := func(w http.ResponseWriter, r *http.Request) {
			h := r.Header.Get("Authorization")
			if h == "" || !strings.HasPrefix(strings.ToLower(h), "bearer ") {
				writeMiddlewareError(w, r, http.StatusUnauthorized, "authentication_error", "bearer token ausente")
				return
			}
			token := strings.TrimSpace(h[len("Bearer "):])
			userID, tenantID, err := auth.ValidateToken(r.Context(), token)
			if err != nil {
				// An unavailable authoritative store is not an expired
				// credential. Prevent automatic refresh/replay on a 401.
				if errors.Is(err, authapp.ErrSessionUnavailable) || errors.Is(err, authapp.ErrIdentityUnavailable) {
					logger.Warn("auth_authoritative_backend_unavailable", slog.String("request_id", middleware.GetReqID(r.Context())))
					writeMiddlewareError(w, r, http.StatusServiceUnavailable, "service_unavailable", "autenticacao indisponivel")
					return
				}
				logger.Warn("auth_invalid_token", slog.Any("err", err), slog.String("request_id", middleware.GetReqID(r.Context())))
				writeMiddlewareError(w, r, http.StatusUnauthorized, "authentication_error", "token invalido")
				return
			}
			ctx := context.WithValue(r.Context(), userKey, AuthUser{UserID: userID, TenantID: tenantID})
			next.ServeHTTP(w, r.WithContext(ctx))
		}
		return http.HandlerFunc(fn)
	}
}

func GetAuthUser(ctx context.Context) (AuthUser, bool) {
	v, ok := ctx.Value(userKey).(AuthUser)
	return v, ok
}
