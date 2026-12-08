//go:build integration

package integration_test

import (
	"context"
	"errors"
	"fmt"
	"os"
	"testing"
	"time"

	"github.com/example/sistemaemgo/internal/modules/common"
	invinfra "github.com/example/sistemaemgo/internal/modules/inventory/infrastructure"
	"github.com/google/uuid"
	"github.com/jackc/pgx/v5/pgxpool"
)

func TestHistoricalProductUpdateTenantBoundary(t *testing.T) {
	if os.Getenv("GITHUB_ACTIONS") != "true" || os.Getenv("RUNNER_ENVIRONMENT") != "github-hosted" {
		t.Skip("requires hosted disposable integration database")
	}
	cfg, err := pgxpool.ParseConfig(os.Getenv("TEST_DATABASE_URL"))
	if err != nil || cfg.ConnConfig.Host != "localhost" || cfg.ConnConfig.Port != 5433 || cfg.ConnConfig.Database != "sistemaemgo" {
		t.Fatal("unexpected integration database configuration")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	pool, err := pgxpool.NewWithConfig(ctx, cfg)
	if err != nil {
		t.Fatal(err)
	}
	defer pool.Close()
	tx, err := pool.Begin(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer tx.Rollback(context.Background())

	suffix := time.Now().UnixNano() % 100000000000000
	createTenant := func(i int64) string {
		t.Helper()
		var id string
		if err := tx.QueryRow(ctx, "INSERT INTO companies(legal_name,trade_name,cnpj) VALUES ('RC1 boundary','RC1 boundary',$1) RETURNING id::text", fmt.Sprintf("%014d", (suffix+i)%100000000000000)).Scan(&id); err != nil {
			t.Fatal(err)
		}
		return id
	}
	a, b := createTenant(0), createTenant(1)
	var id string
	if err := tx.QueryRow(ctx, "INSERT INTO products(tenant_id,sku,name,unit,price_cash) VALUES ($1,$2,'RC1 original','UN',2) RETURNING id::text", a, uuid.NewString()).Scan(&id); err != nil {
		t.Fatal(err)
	}
	repo := invinfra.NewProductsRepo(pool)
	products, err := repo.GetManyByIDs(ctx, tx, a, []string{id})
	if err != nil || len(products) != 1 {
		t.Fatalf("fixture lookup: %v", err)
	}
	original := products[id]
	update := original
	update.Name = "RC1 changed"
	for _, target := range []string{b, a} {
		targetID := id
		if target == a {
			targetID = uuid.NewString()
		}
		if err := repo.Update(ctx, tx, target, targetID, update, false); !errors.Is(err, common.ErrNotFound) {
			t.Fatalf("foreign or absent product update: %v", err)
		}
	}
	var name string
	if err := tx.QueryRow(ctx, "SELECT name FROM products WHERE tenant_id=$1 AND id=$2", a, id).Scan(&name); err != nil || name != original.Name {
		t.Fatalf("refused update changed original: %v", err)
	}
	if err := repo.Update(ctx, tx, a, id, update, false); err != nil {
		t.Fatalf("valid local update: %v", err)
	}
	if err := tx.QueryRow(ctx, "SELECT name FROM products WHERE tenant_id=$1 AND id=$2", a, id).Scan(&name); err != nil || name != update.Name {
		t.Fatalf("valid update not applied: %v", err)
	}
}
