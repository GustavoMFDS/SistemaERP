//go:build integration

package integration_test

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"os"
	"testing"
	"time"

	"github.com/example/sistemaemgo/internal/modules/audit"
	"github.com/example/sistemaemgo/internal/modules/common"
	invapp "github.com/example/sistemaemgo/internal/modules/inventory/application"
	invinfra "github.com/example/sistemaemgo/internal/modules/inventory/infrastructure"
	"github.com/example/sistemaemgo/internal/platform"
	"github.com/example/sistemaemgo/internal/platform/db"
	"github.com/go-playground/validator/v10"
	"github.com/google/uuid"
	"github.com/jackc/pgx/v5/pgxpool"
)

func TestProductMutationRollsBackWhenAuditActorIsOutsideTenant(t *testing.T) {
	dsn := os.Getenv("TEST_DATABASE_URL")
	if dsn == "" {
		t.Skip("TEST_DATABASE_URL not set")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	pool, err := pgxpool.New(ctx, dsn)
	if err != nil {
		t.Fatal(err)
	}
	defer pool.Close()
	var tenants, users []string
	defer func() {
		cleanup, stop := context.WithTimeout(context.Background(), 10*time.Second)
		defer stop()
		for _, tenant := range tenants {
			for _, q := range []string{
				"DELETE FROM audit_logs WHERE tenant_id=$1",
				"DELETE FROM inventory_balances WHERE tenant_id=$1",
				"DELETE FROM products WHERE tenant_id=$1",
				"DELETE FROM user_tenants WHERE tenant_id=$1",
			} {
				if _, err := pool.Exec(cleanup, q, tenant); err != nil {
					t.Errorf("cleanup owned fixture: %v", err)
				}
			}
		}
		for _, user := range users {
			if _, err := pool.Exec(cleanup, "DELETE FROM users WHERE id=$1", user); err != nil {
				t.Errorf("cleanup owned user: %v", err)
			}
		}
		for _, tenant := range tenants {
			if _, err := pool.Exec(cleanup, "DELETE FROM companies WHERE id=$1", tenant); err != nil {
				t.Errorf("cleanup owned company: %v", err)
			}
		}
	}()
	suffix := time.Now().UnixNano() % 100000000000000
	createIdentity := func(i int64) (string, string) {
		t.Helper()
		var tenant, user string
		if err := pool.QueryRow(ctx, "INSERT INTO companies(legal_name,trade_name,cnpj) VALUES ('Audit CI','Audit CI',$1) RETURNING id::text", fmt.Sprintf("%014d", (suffix+i)%100000000000000)).Scan(&tenant); err != nil {
			t.Fatal(err)
		}
		tenants = append(tenants, tenant)
		if err := pool.QueryRow(ctx, "INSERT INTO users(email,name,password_hash,active) VALUES ($1,'Audit CI','not-a-real-password-hash',true) RETURNING id::text", uuid.NewString()+"@example.invalid").Scan(&user); err != nil {
			t.Fatal(err)
		}
		users = append(users, user)
		if _, err := pool.Exec(ctx, "INSERT INTO user_tenants(user_id,tenant_id,active) VALUES ($1,$2,true)", user, tenant); err != nil {
			t.Fatal(err)
		}
		return tenant, user
	}
	a, actorA := createIdentity(0)
	_, actorB := createIdentity(1)
	svc := invapp.NewProductsService(db.NewPgxUnitOfWork(pool), invinfra.NewProductsRepo(pool), audit.New(pool, slog.Default()), validator.New(), slog.Default())
	req := invapp.ProductCreateRequest{
		SKU: "CI-AUDIT-" + uuid.NewString(), Name: "Audit fixture", Unit: "UN",
		CostPrice: platform.NewMoneyCents(100), PriceCash: platform.NewMoneyCents(250),
		MinStock: platform.NewQuantityMilli(0), Active: true,
	}
	if _, err := svc.Create(ctx, a, actorB, req); !errors.Is(err, common.ErrForbidden) {
		t.Fatalf("foreign actor create: %v", err)
	}
	var products, balances, logs int
	if err := pool.QueryRow(ctx, "SELECT (SELECT count(*) FROM products WHERE tenant_id=$1), (SELECT count(*) FROM inventory_balances WHERE tenant_id=$1), (SELECT count(*) FROM audit_logs WHERE tenant_id=$1)", a).Scan(&products, &balances, &logs); err != nil || products != 0 || balances != 0 || logs != 0 {
		t.Fatalf("create rollback: products=%d balances=%d audits=%d err=%v", products, balances, logs, err)
	}
	id, err := svc.Create(ctx, a, actorA, req)
	if err != nil {
		t.Fatal(err)
	}
	update := req
	update.Name = "Updated audit fixture"
	update.PriceCash = platform.NewMoneyCents(300)
	if err := svc.Update(ctx, a, actorB, id, false, update); !errors.Is(err, common.ErrForbidden) {
		t.Fatalf("foreign actor update: %v", err)
	}
	var name, price string
	if err := pool.QueryRow(ctx, "SELECT name,price_cash::text FROM products WHERE tenant_id=$1 AND id=$2", a, id).Scan(&name, &price); err != nil || name != req.Name || price != "2.50" {
		t.Fatalf("update rollback: name=%q price=%s err=%v", name, price, err)
	}
	if err := svc.Update(ctx, a, actorA, id, false, update); err != nil {
		t.Fatal(err)
	}
	var creates, updates, foreign int
	if err := pool.QueryRow(ctx, "SELECT count(*) FILTER (WHERE action='product.create'),count(*) FILTER (WHERE action='product.update'),count(*) FILTER (WHERE actor_user_id<>$2) FROM audit_logs WHERE tenant_id=$1 AND resource_id=$3", a, actorA, id).Scan(&creates, &updates, &foreign); err != nil || creates != 1 || updates != 1 || foreign != 0 {
		t.Fatalf("audit counts: create=%d update=%d foreign=%d err=%v", creates, updates, foreign, err)
	}
}
