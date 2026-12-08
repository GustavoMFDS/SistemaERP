package handlers

import (
	"net/http"
	"net/http/httptest"
	"testing"
)

func TestRequireRouteUUID(t *testing.T) {
	for _, tc := range []struct {
		id   string
		want bool
	}{
		{"11111111-1111-1111-1111-111111111111", true},
		{"AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA", true},
		{"", false},
		{"not-a-uuid", false},
		{"11111111-1111-1111-1111-11111111111x", false},
	} {
		w := httptest.NewRecorder()
		r := httptest.NewRequest(http.MethodGet, "/", nil)
		if got := requireRouteUUID(w, r, tc.id); got != tc.want {
			t.Fatalf("UUID %q accepted=%v want=%v", tc.id, got, tc.want)
		}
		if !tc.want && w.Code != http.StatusUnprocessableEntity {
			t.Fatalf("UUID %q returned status %d", tc.id, w.Code)
		}
	}
}
