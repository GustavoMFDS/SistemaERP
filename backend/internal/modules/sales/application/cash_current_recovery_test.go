package application

import (
	"context"
	"errors"
	"testing"

	"github.com/example/sistemaemgo/internal/modules/common"
	sales "github.com/example/sistemaemgo/internal/modules/sales/domain"
	"github.com/example/sistemaemgo/internal/platform/db"
)

type recoveryCashRepo struct {
	CashRepository
	status string
	err    error
}

func (r recoveryCashRepo) GetOpenSession(context.Context, string) (sales.CashSession, error) {
	return sales.CashSession{ID: "cash-1", Status: "open"}, nil
}

func (r recoveryCashRepo) GetSession(context.Context, db.DBTX, string, string) (sales.CashSession, error) {
	return sales.CashSession{ID: "cash-1", Status: r.status}, r.err
}

type recoveryCashTx struct{ db.Tx }

func (recoveryCashTx) Rollback(context.Context) error { return nil }

type recoveryCashUOW struct{}

func (recoveryCashUOW) Begin(context.Context) (db.Tx, error) { return recoveryCashTx{}, nil }

func TestCurrentCashRecoveryDistinguishesFailureFromClosed(t *testing.T) {
	backendErr := errors.New("synthetic database failure")
	for _, tc := range []struct {
		name, status  string
		repoErr, want error
	}{
		{"database failure", "", backendErr, backendErr},
		{"deadline", "", context.DeadlineExceeded, context.DeadlineExceeded},
		{"missing", "", common.ErrNotFound, common.ErrCashSessionClosed},
		{"closed", "closed", nil, common.ErrCashSessionClosed},
	} {
		t.Run(tc.name, func(t *testing.T) {
			svc := &CashService{uow: recoveryCashUOW{}, cash: recoveryCashRepo{status: tc.status, err: tc.repoErr}}
			_, _, err := svc.CurrentSessionWithExpectedCash(context.Background(), "tenant-1")
			if !errors.Is(err, tc.want) {
				t.Fatalf("got %v, want %v", err, tc.want)
			}
		})
	}
}
