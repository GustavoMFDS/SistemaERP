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

	"github.com/example/sistemaemgo/internal/config"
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

func TestInventoryAdjustmentIsTenantScopedAndAuditedAtomically(t *testing.T) {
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
			for _, query := range []string{
				"DELETE FROM audit_logs WHERE tenant_id=$1",
				"DELETE FROM inventory_movements WHERE tenant_id=$1",
				"DELETE FROM inventory_balances WHERE tenant_id=$1",
				"DELETE FROM products WHERE tenant_id=$1",
				"DELETE FROM user_tenants WHERE tenant_id=$1",
			} {
				if _, err := pool.Exec(cleanup, query, tenant); err != nil {
					t.Errorf("cleanup inventory fixture: %v", err)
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
	identity := func(i int64) (string, string) {
		t.Helper()
		var tenant, actor string
		if err := pool.QueryRow(ctx, "INSERT INTO companies(legal_name,trade_name,cnpj) VALUES ('Inventory CI','Inventory CI',$1) RETURNING id::text", fmt.Sprintf("%014d", (suffix+i)%100000000000000)).Scan(&tenant); err != nil {
			t.Fatal(err)
		}
		tenants = append(tenants, tenant)
		if err := pool.QueryRow(ctx, "INSERT INTO users(email,name,password_hash,active) VALUES ($1,'Inventory CI','not-a-real-password-hash',true) RETURNING id::text", uuid.NewString()+"@example.invalid").Scan(&actor); err != nil {
			t.Fatal(err)
		}
		users = append(users, actor)
		if _, err := pool.Exec(ctx, "INSERT INTO user_tenants(user_id,tenant_id,active) VALUES ($1,$2,true)", actor, tenant); err != nil {
			t.Fatal(err)
		}
		return tenant, actor
	}
	a, actorA := identity(0)
	b, actorB := identity(1)
	var product string
	if err := pool.QueryRow(ctx, "INSERT INTO products(tenant_id,sku,name,unit,cost_price,price_cash) VALUES ($1,$2,'Inventory CI','UN',1,2) RETURNING id::text", a, uuid.NewString()).Scan(&product); err != nil {
		t.Fatal(err)
	}
	svc := invapp.NewInventoryService(config.Config{}, db.NewPgxUnitOfWork(pool), invinfra.NewInventoryRepo(pool), invinfra.NewProductsRepo(pool), audit.New(pool, slog.Default()), validator.New(), slog.Default())
	req := invapp.InventoryAdjustRequest{ProductID: product, Delta: platform.NewQuantityMilli(2000), Reason: "inventory integration", Type: "adjustment"}
	check := func(tenant string, balances, movements, audits int) {
		t.Helper()
		var gotBalances, gotMovements, gotAudits int
		if err := pool.QueryRow(ctx, "SELECT (SELECT count(*) FROM inventory_balances WHERE tenant_id=$1), (SELECT count(*) FROM inventory_movements WHERE tenant_id=$1), (SELECT count(*) FROM audit_logs WHERE tenant_id=$1 AND action='inventory.adjust')", tenant).Scan(&gotBalances, &gotMovements, &gotAudits); err != nil || gotBalances != balances || gotMovements != movements || gotAudits != audits {
			t.Fatalf("inventory effects: balances=%d movements=%d audits=%d err=%v", gotBalances, gotMovements, gotAudits, err)
		}
	}
	if err := svc.Adjust(ctx, b, actorB, req); !errors.Is(err, common.ErrNotFound) {
		t.Fatalf("foreign product without balance: %v", err)
	}
	check(a, 0, 0, 0)
	check(b, 0, 0, 0)
	if err := svc.Adjust(ctx, a, actorB, req); !errors.Is(err, common.ErrForbidden) {
		t.Fatalf("foreign actor adjustment: %v", err)
	}
	check(a, 0, 0, 0)
	if _, err := pool.Exec(ctx, "UPDATE user_tenants SET active=false WHERE tenant_id=$1 AND user_id=$2", a, actorA); err != nil {
		t.Fatal(err)
	}
	if err := svc.Adjust(ctx, a, actorA, req); !errors.Is(err, common.ErrForbidden) {
		t.Fatalf("inactive actor adjustment: %v", err)
	}
	check(a, 0, 0, 0)
	if _, err := pool.Exec(ctx, "UPDATE user_tenants SET active=true WHERE tenant_id=$1 AND user_id=$2", a, actorA); err != nil {
		t.Fatal(err)
	}
	if err := svc.Adjust(ctx, a, actorA, req); err != nil {
		t.Fatal(err)
	}
	check(a, 1, 1, 1)
	if err := svc.Adjust(ctx, b, actorB, req); !errors.Is(err, common.ErrNotFound) {
		t.Fatalf("foreign product with balance: %v", err)
	}
	check(b, 0, 0, 0)
	if err := svc.Adjust(ctx, a, actorB, req); !errors.Is(err, common.ErrForbidden) {
		t.Fatalf("foreign actor existing balance: %v", err)
	}
	check(a, 1, 1, 1)
	var qty string
	if err := pool.QueryRow(ctx, "SELECT qty_on_hand::text FROM inventory_balances WHERE tenant_id=$1 AND product_id=$2", a, product).Scan(&qty); err != nil || qty != "2.000" {
		t.Fatalf("committed balance %s err=%v", qty, err)
	}
	var matching int
	if err := pool.QueryRow(ctx, "SELECT count(*) FROM audit_logs WHERE tenant_id=$1 AND resource_id=$2 AND actor_user_id=$3 AND action='inventory.adjust'", a, product, actorA).Scan(&matching); err != nil || matching != 1 {
		t.Fatalf("audit attribution count=%d err=%v", matching, err)
	}
}
