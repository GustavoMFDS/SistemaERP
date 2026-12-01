package handlers

import (
	"errors"
	"log/slog"
	"net/http"
	"strings"
	"time"

	"github.com/example/sistemaemgo/internal/config"
	"github.com/example/sistemaemgo/internal/httpapi/middleware"
	"github.com/example/sistemaemgo/internal/modules/audit"
	authapp "github.com/example/sistemaemgo/internal/modules/auth/application"
	"github.com/example/sistemaemgo/internal/modules/common"
	"github.com/redis/go-redis/v9"
)

type AuthHandler struct {
	cfg    config.Config
	auth   *authapp.AuthService
	audit  *audit.Service
	rdb    *redis.Client
	logger *slog.Logger
}

type loginRequest struct {
	Email    string `json:"email"`
	Password string `json:"password"`
}

func NewAuthHandler(cfg config.Config, auth *authapp.AuthService, auditSvc *audit.Service, rdb *redis.Client, logger *slog.Logger) *AuthHandler {
	return &AuthHandler{cfg: cfg, auth: auth, audit: auditSvc, rdb: rdb, logger: logger}
}

func (h *AuthHandler) Login(w http.ResponseWriter, r *http.Request) {
	noStore(w)
	var req loginRequest
	if err := readJSON(w, r, &req); err != nil {
		writeError(w, r, http.StatusBadRequest, "validation_error", err.Error(), nil)
		return
	}
	req.Email = strings.TrimSpace(req.Email)
	allowed, limitErr := h.allowLoginIdentifier(r, req.Email)
	if limitErr != nil {
		writeError(w, r, http.StatusServiceUnavailable, "service_unavailable", "rate limit backend unavailable", nil)
		return
	}
	if !allowed {
		writeError(w, r, http.StatusTooManyRequests, "rate_limit", "rate limit exceeded", nil)
		return
	}
	resp, user, err := h.auth.Login(r.Context(), req.Email, req.Password)
	if err != nil {
		// Do not reveal whether a login identifier exists or is disabled.
		requestID, ip, userAgent := audit.RequestContext(r)
		h.audit.Record(r.Context(), audit.Event{
			Action:       "auth.login",
			ResourceType: "user",
			Outcome:      "failure",
			Metadata:     map[string]any{"reason": "invalid_credentials_or_inactive"},
			RequestID:    requestID,
			IP:           ip,
			UserAgent:    userAgent,
		})
		writeError(w, r, http.StatusUnauthorized, "authentication_error", "credenciais invalidas", nil)
		return
	}
	setRefreshCookie(w, h.cfg, resp.RefreshToken, h.cfg.RefreshTokenTTL)
	requestID, ip, userAgent := audit.RequestContext(r)
	h.audit.Record(r.Context(), audit.Event{
		TenantID:     user.TenantID,
		ActorUserID:  user.ID,
		Action:       "auth.login",
		ResourceType: "user",
		ResourceID:   user.ID,
		Outcome:      "success",
		RequestID:    requestID,
		IP:           ip,
		UserAgent:    userAgent,
	})
	writeJSON(w, http.StatusOK, map[string]any{"token": publicTokenResponse(resp), "user": user})
}

func (h *AuthHandler) allowLoginIdentifier(r *http.Request, email string) (bool, error) {
	identifierHash := middleware.HashRateLimitIdentifier(email)
	ip := middleware.RateLimitByIP(r)
	idAllowed, err := middleware.AllowRateLimit(r.Context(), h.rdb, "auth_login_identifier", identifierHash, h.cfg.RateLimitLoginID, time.Minute, h.cfg.IsProdLike())
	if err != nil {
		return false, err
	}
	combinedAllowed, err := middleware.AllowRateLimit(r.Context(), h.rdb, "auth_login_ip_identifier", ip+":"+identifierHash, h.cfg.RateLimitLoginIPID, time.Minute, h.cfg.IsProdLike())
	if err != nil {
		return false, err
	}
	return idAllowed && combinedAllowed, nil
}

func (h *AuthHandler) Refresh(w http.ResponseWriter, r *http.Request) {
	noStore(w)
	token := refreshTokenFromCookie(r, h.cfg)
	resp, userID, tenantID, err := h.auth.RefreshWithSubject(r.Context(), token)
	if err != nil {
		reason := "invalid_or_expired"
		switch {
		case errors.Is(err, authapp.ErrSessionUnavailable):
			reason = "session_backend_unavailable"
		case errors.Is(err, authapp.ErrSessionConflict):
			reason = "session_conflict"
		default:
			clearRefreshCookie(w, h.cfg)
		}
		requestID, ip, userAgent := audit.RequestContext(r)
		h.audit.Record(r.Context(), audit.Event{
			Action:       "auth.refresh",
			ResourceType: "refresh_token",
			Outcome:      "failure",
			Metadata:     map[string]any{"reason": reason},
			RequestID:    requestID,
			IP:           ip,
			UserAgent:    userAgent,
		})
		if errors.Is(err, authapp.ErrSessionUnavailable) {
			writeError(w, r, http.StatusServiceUnavailable, "service_unavailable", "sessao indisponivel", nil)
		} else {
			writeError(w, r, http.StatusUnauthorized, "authentication_error", "token invalido", nil)
		}
		return
	}
	setRefreshCookie(w, h.cfg, resp.RefreshToken, h.cfg.RefreshTokenTTL)
	requestID, ip, userAgent := audit.RequestContext(r)
	h.audit.Record(r.Context(), audit.Event{
		TenantID:     tenantID,
		ActorUserID:  userID,
		Action:       "auth.refresh",
		ResourceType: "refresh_token",
		Outcome:      "success",
		RequestID:    requestID,
		IP:           ip,
		UserAgent:    userAgent,
	})
	writeJSON(w, http.StatusOK, publicTokenResponse(resp))
}

func (h *AuthHandler) Logout(w http.ResponseWriter, r *http.Request) {
	noStore(w)
	token := refreshTokenFromCookie(r, h.cfg)
	userID, tenantID, _ := h.auth.IdentifyRefreshToken(token)
	requestID, ip, userAgent := audit.RequestContext(r)

	if err := h.auth.Logout(r.Context(), token); err != nil {
		reason := "revocation_unavailable"
		if errors.Is(err, authapp.ErrSessionConflict) {
			reason = "session_conflict"
		}
		h.audit.Record(r.Context(), audit.Event{
			TenantID:     tenantID,
			ActorUserID:  userID,
			Action:       "auth.logout",
			ResourceType: "refresh_token",
			Outcome:      "failure",
			Metadata:     map[string]any{"reason": reason},
			RequestID:    requestID,
			IP:           ip,
			UserAgent:    userAgent,
		})
		if errors.Is(err, authapp.ErrSessionConflict) {
			writeError(w, r, http.StatusConflict, "session_conflict", "sessao alterada", nil)
		} else {
			writeError(w, r, http.StatusServiceUnavailable, "service_unavailable", "nao foi possivel revogar a sessao", nil)
		}
		return
	}

	clearRefreshCookie(w, h.cfg)
	h.audit.Record(r.Context(), audit.Event{
		TenantID:     tenantID,
		ActorUserID:  userID,
		Action:       "auth.logout",
		ResourceType: "refresh_token",
		Outcome:      "success",
		RequestID:    requestID,
		IP:           ip,
		UserAgent:    userAgent,
	})
	writeJSON(w, http.StatusOK, map[string]any{"status": "logged_out"})
}

func (h *AuthHandler) Me(w http.ResponseWriter, r *http.Request) {
	noStore(w)
	au, ok := middleware.GetAuthUser(r.Context())
	if !ok {
		writeError(w, r, http.StatusUnauthorized, "authentication_error", "nao autenticado", nil)
		return
	}
	info, err := h.auth.GetUserInfo(r.Context(), au.UserID, au.TenantID)
	if err != nil {
		writeError(w, r, http.StatusNotFound, "not_found", "usuario nao encontrado", nil)
		return
	}
	writeJSON(w, http.StatusOK, info)
}

func (h *AuthHandler) Tenants(w http.ResponseWriter, r *http.Request) {
	noStore(w)
	au, ok := middleware.GetAuthUser(r.Context())
	if !ok {
		writeError(w, r, http.StatusUnauthorized, "authentication_error", "nao autenticado", nil)
		return
	}
	items, err := h.auth.ListActiveTenants(r.Context(), au.UserID, au.TenantID)
	if err != nil {
		if errors.Is(err, common.ErrForbidden) {
			writeError(w, r, http.StatusForbidden, "authorization_error", "acesso negado", nil)
			return
		}
		writeError(w, r, http.StatusInternalServerError, "internal_error", "nao foi possivel consultar empresas", nil)
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"items": items, "current_tenant_id": au.TenantID})
}

func publicTokenResponse(resp authapp.TokenResponse) map[string]any {
	return map[string]any{
		"access_token": resp.AccessToken,
		"token_type":   resp.TokenType,
		"expires_in":   resp.ExpiresIn,
	}
}

func noStore(w http.ResponseWriter) {
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("Pragma", "no-cache")
}

const localRefreshCookieName = "sistemaemgo_refresh_token"

func refreshCookieName(cfg config.Config) string {
	if cfg.IsProdLike() {
		return "__Host-refresh_token"
	}
	return localRefreshCookieName
}

func setRefreshCookie(w http.ResponseWriter, cfg config.Config, token string, ttl time.Duration) {
	if token == "" {
		return
	}
	http.SetCookie(w, &http.Cookie{
		Name:     refreshCookieName(cfg),
		Value:    token,
		Path:     "/",
		HttpOnly: true,
		Secure:   cfg.IsProdLike(),
		SameSite: http.SameSiteStrictMode,
		MaxAge:   int(ttl.Seconds()),
	})
}

func clearRefreshCookie(w http.ResponseWriter, cfg config.Config) {
	http.SetCookie(w, &http.Cookie{
		Name:     refreshCookieName(cfg),
		Value:    "",
		Path:     "/",
		HttpOnly: true,
		Secure:   cfg.IsProdLike(),
		SameSite: http.SameSiteStrictMode,
		MaxAge:   -1,
	})
}

func refreshTokenFromCookie(r *http.Request, cfg config.Config) string {
	c, err := r.Cookie(refreshCookieName(cfg))
	if err != nil {
		return ""
	}
	return c.Value
}
