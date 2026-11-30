//go:build integration

package integration_test

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"log/slog"
	"os"
	"testing"
	"time"

	"github.com/example/sistemaemgo/internal/modules/audit"
	"github.com/example/sistemaemgo/internal/modules/common"
	fiscapp "github.com/example/sistemaemgo/internal/modules/fiscal/application"
	fiscinfra "github.com/example/sistemaemgo/internal/modules/fiscal/infrastructure"
	fiscmvp "github.com/example/sistemaemgo/internal/modules/fiscal/providers/mvp"
	invinfra "github.com/example/sistemaemgo/internal/modules/inventory/infrastructure"
	salesinfra "github.com/example/sistemaemgo/internal/modules/sales/infrastructure"
	"github.com/example/sistemaemgo/internal/platform/db"
	"github.com/go-playground/validator/v10"
	"github.com/google/uuid"
	"github.com/jackc/pgx/v5/pgxpool"
)

func TestFiscalGenerationCommitsInvoiceXMLAndAuditTogether(t *testing.T) {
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
	var tenant, actor, outsider, product, register, session, sale string
	defer func() {
		cleanup, stop := context.WithTimeout(context.Background(), 10*time.Second)
		defer stop()
		if tenant != "" {
			for _, q := range []string{
				"DELETE FROM audit_logs WHERE tenant_id=$1",
				"DELETE FROM invoice_xml_files WHERE tenant_id=$1",
				"DELETE FROM invoices WHERE tenant_id=$1",
				"DELETE FROM sale_items WHERE tenant_id=$1",
				"DELETE FROM sales WHERE tenant_id=$1",
				"DELETE FROM cash_sessions WHERE tenant_id=$1",
				"DELETE FROM cash_registers WHERE tenant_id=$1",
				"DELETE FROM inventory_balances WHERE tenant_id=$1",
				"DELETE FROM products WHERE tenant_id=$1",
				"DELETE FROM user_tenants WHERE tenant_id=$1",
			} {
				if _, err := pool.Exec(cleanup, q, tenant); err != nil {
					t.Errorf("cleanup owned fiscal fixture: %v", err)
				}
			}
		}
		for _, user := range []string{actor, outsider} {
			if user != "" {
				if _, err := pool.Exec(cleanup, "DELETE FROM users WHERE id=$1", user); err != nil {
					t.Errorf("cleanup owned actor: %v", err)
				}
			}
		}
		if tenant != "" {
			if _, err := pool.Exec(cleanup, "DELETE FROM companies WHERE id=$1", tenant); err != nil {
				t.Errorf("cleanup owned company: %v", err)
			}
		}
	}()
	insert := func(dst *string, query string, args ...any) {
		t.Helper()
		if err := pool.QueryRow(ctx, query, args...).Scan(dst); err != nil {
			t.Fatal(err)
		}
	}
	insert(&tenant, "INSERT INTO companies(legal_name,trade_name,cnpj) VALUES ('Fiscal CI','Fiscal CI',$1) RETURNING id::text", fmt.Sprintf("%014d", time.Now().UnixNano()%100000000000000))
	for _, dst := range []*string{&actor, &outsider} {
		insert(dst, "INSERT INTO users(email,name,password_hash,active) VALUES ($1,'Fiscal CI','not-a-real-password-hash',true) RETURNING id::text", uuid.NewString()+"@example.invalid")
	}
	if _, err := pool.Exec(ctx, "INSERT INTO user_tenants(user_id,tenant_id,active) VALUES ($1,$2,true)", actor, tenant); err != nil {
		t.Fatal(err)
	}
	insert(&product, "INSERT INTO products(tenant_id,sku,name,unit,cost_price,price_cash,ncm) VALUES ($1,$2,'Fiscal CI','un',6,10,'22021000') RETURNING id::text", tenant, uuid.NewString())
	insert(&register, "INSERT INTO cash_registers(tenant_id,name,active) VALUES ($1,$2,true) RETURNING id::text", tenant, uuid.NewString())
	insert(&session, "INSERT INTO cash_sessions(tenant_id,cash_register_id,opened_by_user_id,opening_amount,status) VALUES ($1,$2,$3,0,'open') RETURNING id::text", tenant, register, actor)
	insert(&sale, "INSERT INTO sales(tenant_id,cash_session_id,status,subtotal,discount_value,total,profit_estimated,created_by_user_id) VALUES ($1,$2,'finalized',10,0,10,4,$3) RETURNING id::text", tenant, session, actor)
	if _, err := pool.Exec(ctx, "INSERT INTO sale_items(tenant_id,sale_id,product_id,qty,unit_price,discount_value,subtotal,cost_unit) VALUES ($1,$2,$3,1,10,0,10,6)", tenant, sale, product); err != nil {
		t.Fatal(err)
	}
	svc := fiscapp.NewFiscalServiceWithProvider(db.NewPgxUnitOfWork(pool), fiscinfra.NewFiscalRepo(pool), salesinfra.NewSalesRepo(pool), invinfra.NewProductsRepo(pool), fiscmvp.New(), audit.New(pool, slog.Default()), validator.New(), slog.Default())
	req := fiscapp.GenerateXMLRequest{SaleID: sale}
	// Existing user without membership must be rejected before any business
	// write. The committed invoice, XML and audit counts must remain zero.
	if inv, xml, err := svc.GenerateNFeXML(ctx, tenant, outsider, req); !errors.Is(err, common.ErrForbidden) || inv != "" || xml != "" {
		t.Fatalf("generation foreign actor: %v", err)
	}
	var invoices, xmls, audits int
	counts := func() {
		t.Helper()
		if err := pool.QueryRow(ctx, "SELECT (SELECT count(*) FROM invoices WHERE tenant_id=$1),(SELECT count(*) FROM invoice_xml_files WHERE tenant_id=$1),(SELECT count(*) FROM audit_logs WHERE tenant_id=$1)", tenant).Scan(&invoices, &xmls, &audits); err != nil {
			t.Fatal(err)
		}
	}
	counts()
	if invoices != 0 || xmls != 0 || audits != 0 {
		t.Fatal("failed generation left committed evidence")
	}
	if _, err := pool.Exec(ctx, "UPDATE user_tenants SET active=false WHERE tenant_id=$1 AND user_id=$2", tenant, actor); err != nil {
		t.Fatal(err)
	}
	if inv, xml, err := svc.GenerateNFeXML(ctx, tenant, actor, req); !errors.Is(err, common.ErrForbidden) || inv != "" || xml != "" {
		t.Fatalf("generation inactive actor: %v", err)
	}
	counts()
	if invoices != 0 || xmls != 0 || audits != 0 {
		t.Fatal("inactive actor generation left committed evidence")
	}
	if _, err := pool.Exec(ctx, "UPDATE user_tenants SET active=true WHERE tenant_id=$1 AND user_id=$2", tenant, actor); err != nil {
		t.Fatal(err)
	}
	invoice, xml, err := svc.GenerateNFeXML(ctx, tenant, actor, req)
	if err != nil || invoice == "" || xml == "" {
		t.Fatalf("generation: %v", err)
	}
	counts()
	if invoices != 1 || xmls != 1 || audits != 1 {
		t.Fatal("generation did not commit invoice, XML and audit together")
	}
	for _, event := range []audit.Event{{ActorUserID: outsider}, {ActorUserID: actor, IP: "invalid-inet-ci"}} {
		if name, content, err := svc.DownloadXML(ctx, tenant, xml, event); err == nil || name != "" || content != nil {
			t.Fatal("failed audited download released XML")
		}
	}
	counts()
	if audits != 1 {
		t.Fatal("failed downloads committed audit rows")
	}
	name, content, err := svc.DownloadXML(ctx, tenant, xml, audit.Event{ActorUserID: actor})
	if err != nil || name == "" || len(content) == 0 {
		t.Fatalf("audited download: %v", err)
	}
	sum := sha256.Sum256(content)
	var storedHash string
	if err := pool.QueryRow(ctx, "SELECT sha256 FROM invoice_xml_files WHERE tenant_id=$1 AND id=$2 AND invoice_id=$3", tenant, xml, invoice).Scan(&storedHash); err != nil || storedHash != hex.EncodeToString(sum[:]) {
		t.Fatal("download hash mismatch")
	}
	var downloads int
	if err := pool.QueryRow(ctx, "SELECT count(*) FROM audit_logs WHERE tenant_id=$1 AND resource_id=$2 AND actor_user_id=$3 AND action='fiscal.nfe_xml.download'", tenant, xml, actor).Scan(&downloads); err != nil || downloads != 1 {
		t.Fatal("download audit missing or duplicated")
	}
}
