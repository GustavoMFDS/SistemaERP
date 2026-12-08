package infrastructure

import (
	"errors"
	"fmt"
	"testing"

	"github.com/example/sistemaemgo/internal/modules/common"
	"github.com/jackc/pgx/v5/pgconn"
)

func TestExportConflictClassification(t *testing.T) {
	if err := exportConflict(fmt.Errorf("wrapped: %w", &pgconn.PgError{Code: "40001"})); !errors.Is(err, common.ErrConflict) {
		t.Fatalf("serialization error not classified as conflict: %v", err)
	}
	other := &pgconn.PgError{Code: "08006"}
	if err := exportConflict(other); err != other {
		t.Fatalf("unrelated database error changed: %v", err)
	}
	if err := exportConflict(nil); err != nil {
		t.Fatalf("nil error changed: %v", err)
	}
}
