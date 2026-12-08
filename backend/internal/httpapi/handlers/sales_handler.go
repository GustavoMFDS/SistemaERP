package handlers

import (
	"net/http"
	"strconv"

	"log/slog"

	"github.com/example/sistemaemgo/internal/httpapi/middleware"
	"github.com/example/sistemaemgo/internal/modules/common"
	salesapp "github.com/example/sistemaemgo/internal/modules/sales/application"
	"github.com/go-chi/chi/v5"
)

type SalesHandler struct {
	svc    *salesapp.SalesService
	logger *slog.Logger
}

func NewSalesHandler(svc *salesapp.SalesService, logger *slog.Logger) *SalesHandler {
	return &SalesHandler{svc: svc, logger: logger}
}

func (h *SalesHandler) List(w http.ResponseWriter, r *http.Request) {
	au, ok := middleware.GetAuthUser(r.Context())
	if !ok {
		writeError(w, r, http.StatusUnauthorized, "authentication_error", "nao autenticado", nil)
		return
	}
	limit, _ := strconv.Atoi(r.URL.Query().Get("limit"))
	offset, _ := strconv.Atoi(r.URL.Query().Get("offset"))
	items, total, err := h.svc.List(r.Context(), au.TenantID, limit, offset)
	if err != nil {
		writeError(w, r, http.StatusInternalServerError, "internal_error", "erro ao listar vendas", nil)
		return
	}
	if !middleware.HasPermission(r.Context(), "finance:read") {
		for i := range items {
			items[i].ProfitEstimated = 0
		}
	}
	writeJSON(w, http.StatusOK, map[string]any{"items": items, "total": total})
}

func (h *SalesHandler) Get(w http.ResponseWriter, r *http.Request) {
	au, ok := middleware.GetAuthUser(r.Context())
	if !ok {
		writeError(w, r, http.StatusUnauthorized, "authentication_error", "nao autenticado", nil)
		return
	}
	id := chi.URLParam(r, "id")
	if !requireRouteUUID(w, r, id) {
		return
	}
	sale, items, pays, err := h.svc.Get(r.Context(), au.TenantID, id)
	if err != nil {
		if err == common.ErrNotFound {
			writeError(w, r, http.StatusNotFound, "not_found", "venda nao encontrada", nil)
		} else {
			writeError(w, r, http.StatusInternalServerError, "internal_error", "erro ao consultar venda", nil)
		}
		return
	}
	if !middleware.HasPermission(r.Context(), "finance:read") {
		sale.ProfitEstimated = 0
		for i := range items {
			items[i].CostUnit = 0
		}
	}
	writeJSON(w, http.StatusOK, map[string]any{"sale": sale, "items": items, "payments": pays})
}

func (h *SalesHandler) CreateAndFinalize(w http.ResponseWriter, r *http.Request) {
	au, ok := middleware.GetAuthUser(r.Context())
	if !ok {
		writeError(w, r, http.StatusUnauthorized, "authentication_error", "nao autenticado", nil)
		return
	}
	idemKey := r.Header.Get("Idempotency-Key")
	var req salesapp.SaleCreateRequest
	if err := readJSON(w, r, &req); err != nil {
		writeError(w, r, http.StatusBadRequest, "validation_error", err.Error(), nil)
		return
	}
	if !requireRouteUUID(w, r, req.CashSessionID) {
		return
	}
	if req.CustomerID != nil && !requireRouteUUID(w, r, *req.CustomerID) {
		return
	}
	for _, item := range req.Items {
		if !requireRouteUUID(w, r, item.ProductID) {
			return
		}
	}
	hasDiscount := req.DiscountValue > 0
	if !hasDiscount {
		for _, item := range req.Items {
			if item.DiscountValue > 0 {
				hasDiscount = true
				break
			}
		}
	}
	if hasDiscount && !middleware.HasPermission(r.Context(), "sale:discount") {
		writeError(w, r, http.StatusForbidden, "authorization_error", "permissao insuficiente para desconto", nil)
		return
	}

	saleID, total, created, err := h.svc.CreateAndFinalize(r.Context(), au.TenantID, au.UserID, idemKey, req)
	if err == common.ErrPriceChanged {
		writeError(w, r, http.StatusConflict, "price_changed", "preco do produto mudou; confira o pagamento antes de qualquer ajuste", nil)
		return
	}
	if err != nil {
		status := http.StatusBadRequest
		switch err {
		case common.ErrValidation:
			status = http.StatusUnprocessableEntity
		case common.ErrInsufficientStock:
			status = http.StatusConflict
		case common.ErrCashSessionClosed:
			status = http.StatusConflict
		case common.ErrPaymentsMismatch:
			status = http.StatusConflict
		case common.ErrConflict:
			status = http.StatusConflict
		}
		writeError(w, r, status, errorCodeForStatus(status), friendlyErrorMessage(err), nil)
		return
	}
	code := http.StatusCreated
	if !created {
		code = http.StatusOK
	}
	writeJSON(w, code, map[string]any{"id": saleID, "status": "finalized", "total": total, "replayed": !created})
}

func (h *SalesHandler) Cancel(w http.ResponseWriter, r *http.Request) {
	au, ok := middleware.GetAuthUser(r.Context())
	if !ok {
		writeError(w, r, http.StatusUnauthorized, "authentication_error", "nao autenticado", nil)
		return
	}
	saleID := chi.URLParam(r, "id")
	if !requireRouteUUID(w, r, saleID) {
		return
	}
	var req salesapp.SaleCancelRequest
	if err := readJSON(w, r, &req); err != nil {
		writeError(w, r, http.StatusBadRequest, "validation_error", err.Error(), nil)
		return
	}
	if err := h.svc.Cancel(r.Context(), au.TenantID, au.UserID, saleID, req); err != nil {
		status := http.StatusBadRequest
		switch err {
		case common.ErrNotFound:
			status = http.StatusNotFound
		case common.ErrSaleNotFinalized, common.ErrSaleAlreadyCancelled, common.ErrCashSessionClosed, common.ErrConflict:
			status = http.StatusConflict
		case common.ErrValidation:
			status = http.StatusUnprocessableEntity
		}
		writeError(w, r, status, errorCodeForStatus(status), friendlyErrorMessage(err), nil)
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"status": "cancelled"})
}
