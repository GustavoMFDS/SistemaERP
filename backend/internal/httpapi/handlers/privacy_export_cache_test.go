package handlers

import (
	"net/http"
	"net/http/httptest"
	"testing"
)

func TestPrivacyExportSetsNoStoreOnHandlerRefusal(t *testing.T) {
	h := &PrivacyHandler{}
	w := httptest.NewRecorder()
	h.ExportSubject(w, httptest.NewRequest(http.MethodPost, "/privacy/requests/example/export", nil))
	if w.Code != http.StatusUnauthorized || w.Header().Get("Cache-Control") != "no-store" {
		t.Fatalf("status=%d cache-control=%q", w.Code, w.Header().Get("Cache-Control"))
	}
}
