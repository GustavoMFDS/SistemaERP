package infrastructure

import (
	"errors"
	"testing"

	"github.com/example/sistemaemgo/internal/modules/privacy/application"
	"github.com/jackc/pgx/v5"
)

type exportRowsFixture struct {
	pgx.Rows
	count, index int
	closed       bool
	iterationErr error
}

func (r *exportRowsFixture) Next() bool {
	if r.index >= r.count {
		return false
	}
	r.index++
	return true
}

func (r *exportRowsFixture) Close()     { r.closed = true }
func (r *exportRowsFixture) Err() error { return r.iterationErr }

func TestCollectExportRowsRejectsPartialData(t *testing.T) {
	readErr := errors.New("synthetic read error")
	for _, tc := range []struct {
		name                string
		count, failAt       int
		queryErr, iterErr   error
		want                error
	}{
		{name: "empty"},
		{name: "one", count: 1},
		{name: "exact-limit", count: 200},
		{name: "overflow", count: 201, want: application.ErrExportLimit},
		{name: "query-failure", queryErr: readErr, want: readErr},
		{name: "scan-failure-after-data", count: 3, failAt: 2, want: readErr},
		{name: "iteration-failure-after-data", count: 2, iterErr: readErr, want: readErr},
	} {
		t.Run(tc.name, func(t *testing.T) {
			r := &exportRowsFixture{count: tc.count, iterationErr: tc.iterErr}
			items, err := collectExportRows(r, tc.queryErr, func(_ pgx.Rows) (map[string]any, error) {
				if r.index == tc.failAt {
					return nil, readErr
				}
				return map[string]any{"index": r.index}, nil
			})
			if !errors.Is(err, tc.want) {
				t.Fatalf("error=%v, want %v", err, tc.want)
			}
			if tc.want != nil && items != nil {
				t.Fatal("failed section returned partial data")
			}
			if tc.want == nil && len(items) != tc.count {
				t.Fatalf("count=%d, want %d", len(items), tc.count)
			}
			if tc.queryErr == nil && !r.closed {
				t.Fatal("rows not closed")
			}
		})
	}
}
