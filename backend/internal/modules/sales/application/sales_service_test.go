package application

import (
	"context"
	"errors"
	"sync"
	"testing"

	"github.com/example/sistemaemgo/internal/config"
	"github.com/example/sistemaemgo/internal/modules/common"
	fin "github.com/example/sistemaemgo/internal/modules/finance/domain"
	inv "github.com/example/sistemaemgo/internal/modules/inventory/domain"
	sales "github.com/example/sistemaemgo/internal/modules/sales/domain"
	"github.com/example/sistemaemgo/internal/platform"
	"github.com/example/sistemaemgo/internal/platform/db"
	"github.com/go-playground/validator/v10"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"
)

func TestCreateAndFinalizeRequiresIdempotencyKey(t *testing.T) {
	svc, _, _, _ := newSalesServiceFixture(platform.NewQuantityMilli(10_000))
	req := SaleCreateRequest{
		CashSessionID: "cash-1",
		Items:         []SaleItemRequest{{ProductID: "prod-1", Qty: platform.NewQuantityMilli(1_000)}},
		Payments:      []SalePaymentRequest{{Method: "cash", Amount: platform.NewMoneyCents(1000)}},
	}

	_, _, _, err := svc.CreateAndFinalize(context.Background(), "tenant-1", "user-1", "   ", req)
	if !errors.Is(err, common.ErrValidation) {
		t.Fatalf("want ErrValidation for blank idempotency key, got %v", err)
	}
}

func TestCreateAndFinalizeIgnoresClientTamperedUnitPrice(t *testing.T) {
	svc, salesRepo, _, _ := newSalesServiceFixture(platform.NewQuantityMilli(10_000))
	tampered := platform.NewMoneyCents(1)
	req := SaleCreateRequest{
		CashSessionID: "cash-1",
		Items:         []SaleItemRequest{{ProductID: "prod-1", Qty: platform.NewQuantityMilli(2_000), UnitPrice: &tampered}},
		Payments:      []SalePaymentRequest{{Method: "cash", Amount: platform.NewMoneyCents(2000)}},
	}

	_, total, created, err := svc.CreateAndFinalize(context.Background(), "tenant-1", "user-1", "idem-1", req)
	if err != nil {
		t.Fatalf("CreateAndFinalize: %v", err)
	}
	if !created {
		t.Fatalf("expected created sale")
	}
	if total.Cents() != 2000 {
		t.Fatalf("want total 2000 cents, got %d", total.Cents())
	}
	if got := salesRepo.insertedItems[0].UnitPrice.Cents(); got != 1000 {
		t.Fatalf("backend must use product price 1000 cents, got %d", got)
	}
}

func TestCreateAndFinalizeNormalSaleCreationAndTotal(t *testing.T) {
	svc, salesRepo, invRepo, _ := newSalesServiceFixture(platform.NewQuantityMilli(10_000))
	req := SaleCreateRequest{
		CashSessionID: "cash-1",
		DiscountValue: platform.NewMoneyCents(100),
		Items: []SaleItemRequest{
			{ProductID: "prod-1", Qty: platform.NewQuantityMilli(2_000), DiscountValue: platform.NewMoneyCents(50)},
		},
		Payments: []SalePaymentRequest{{Method: "cash", Amount: platform.NewMoneyCents(1850)}},
	}

	_, total, created, err := svc.CreateAndFinalize(context.Background(), "tenant-1", "user-1", "normal-key", req)
	if err != nil {
		t.Fatalf("CreateAndFinalize: %v", err)
	}
	if !created {
		t.Fatalf("expected created sale")
	}
	if total.Cents() != 1850 {
		t.Fatalf("want total 1850 cents, got %d", total.Cents())
	}
	if got := salesRepo.insertedSales[0].Subtotal.Cents(); got != 2000 {
		t.Fatalf("want subtotal 2000 cents, got %d", got)
	}
	if got := invRepo.stock.Milli(); got != 8_000 {
		t.Fatalf("want stock 8000 milli after sale, got %d", got)
	}
}

func TestCreateAndFinalizeInsufficientStock(t *testing.T) {
	svc, _, _, _ := newSalesServiceFixture(platform.NewQuantityMilli(1_000))
	req := SaleCreateRequest{
		CashSessionID: "cash-1",
		Items:         []SaleItemRequest{{ProductID: "prod-1", Qty: platform.NewQuantityMilli(2_000)}},
		Payments:      []SalePaymentRequest{{Method: "cash", Amount: platform.NewMoneyCents(2000)}},
	}

	_, _, _, err := svc.CreateAndFinalize(context.Background(), "tenant-1", "user-1", "idem-1", req)
	if !errors.Is(err, common.ErrInsufficientStock) {
		t.Fatalf("want ErrInsufficientStock, got %v", err)
	}
}

func TestCreateAndFinalizeIdempotencyReplayAndConflict(t *testing.T) {
	svc, _, _, _ := newSalesServiceFixture(platform.NewQuantityMilli(10_000))
	req := SaleCreateRequest{
		CashSessionID: "cash-1",
		Items:         []SaleItemRequest{{ProductID: "prod-1", Qty: platform.NewQuantityMilli(1_000)}},
		Payments:      []SalePaymentRequest{{Method: "cash", Amount: platform.NewMoneyCents(1000)}},
	}

	_, _, created, err := svc.CreateAndFinalize(context.Background(), "tenant-1", "user-1", "same-key", req)
	if err != nil || !created {
		t.Fatalf("first call err=%v created=%v", err, created)
	}
	_, _, created, err = svc.CreateAndFinalize(context.Background(), "tenant-1", "user-1", "same-key", req)
	if err != nil {
		t.Fatalf("replay err=%v", err)
	}
	if created {
		t.Fatalf("replay should not create a second sale")
	}

	req.Items[0].Qty = platform.NewQuantityMilli(2_000)
	req.Payments[0].Amount = platform.NewMoneyCents(2000)
	_, _, _, err = svc.CreateAndFinalize(context.Background(), "tenant-1", "user-1", "same-key", req)
	if !errors.Is(err, common.ErrConflict) {
		t.Fatalf("want ErrConflict, got %v", err)
	}
}

func TestCreateAndFinalizeUsesPromotionalPrice(t *testing.T) {
	svc, salesRepo, _, productsRepo := newSalesServiceFixture(platform.NewQuantityMilli(10_000))
	promo := platform.NewMoneyCents(750)
	p := productsRepo.products["prod-1"]
	p.PromoPrice = &promo
	productsRepo.products["prod-1"] = p
	req := SaleCreateRequest{
		CashSessionID: "cash-1",
		Items:         []SaleItemRequest{{ProductID: "prod-1", Qty: platform.NewQuantityMilli(2_000)}},
		Payments:      []SalePaymentRequest{{Method: "cash", Amount: platform.NewMoneyCents(1500)}},
	}

	_, total, _, err := svc.CreateAndFinalize(context.Background(), "tenant-1", "user-1", "promo-key", req)
	if err != nil {
		t.Fatalf("CreateAndFinalize: %v", err)
	}
	if total.Cents() != 1500 {
		t.Fatalf("want promo total 1500 cents, got %d", total.Cents())
	}
	if got := salesRepo.insertedItems[0].UnitPrice.Cents(); got != 750 {
		t.Fatalf("want promo unit price 750 cents, got %d", got)
	}
}

func TestCreateAndFinalizeConcurrentDuplicateRequests(t *testing.T) {
	svc, salesRepo, _, _ := newSalesServiceFixture(platform.NewQuantityMilli(10_000))
	req := SaleCreateRequest{
		CashSessionID: "cash-1",
		Items:         []SaleItemRequest{{ProductID: "prod-1", Qty: platform.NewQuantityMilli(1_000)}},
		Payments:      []SalePaymentRequest{{Method: "cash", Amount: platform.NewMoneyCents(1000)}},
	}

	const workers = 8
	var wg sync.WaitGroup
	errs := make(chan error, workers)
	created := make(chan bool, workers)
	for i := 0; i < workers; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			_, _, c, err := svc.CreateAndFinalize(context.Background(), "tenant-1", "user-1", "concurrent-key", req)
			errs <- err
			created <- c
		}()
	}
	wg.Wait()
	close(errs)
	close(created)

	var createdCount int
	for err := range errs {
		if err != nil {
			t.Fatalf("concurrent duplicate returned error: %v", err)
		}
	}
	for c := range created {
		if c {
			createdCount++
		}
	}
	if createdCount != 1 {
		t.Fatalf("want exactly one created request, got %d", createdCount)
	}
	if salesRepo.insertSaleCount != 1 {
		t.Fatalf("want one inserted sale, got %d", salesRepo.insertSaleCount)
	}
}

func TestValidateSalePaymentSemanticsRejectsInstallmentsOutsideCredit(t *testing.T) {
	err := validateSalePaymentSemantics([]SalePaymentRequest{{
		Method:       "pix",
		Installments: 2,
	}})
	if !errors.Is(err, common.ErrValidation) {
		t.Fatalf("want ErrValidation for pix installments, got %v", err)
	}
}

func TestValidateSalePaymentSemanticsRejectsCashProviderMetadata(t *testing.T) {
	provider := "acquirer"
	err := validateSalePaymentSemantics([]SalePaymentRequest{{
		Method:       "cash",
		Installments: 1,
		Provider:     &provider,
	}})
	if !errors.Is(err, common.ErrValidation) {
		t.Fatalf("want ErrValidation for cash provider metadata, got %v", err)
	}
}

func TestValidateSalePaymentSemanticsAllowsCreditInstallments(t *testing.T) {
	provider := "acquirer"
	transactionRef := "txn-123"
	authorizationCode := "auth-456"
	err := validateSalePaymentSemantics([]SalePaymentRequest{{
		Method:            "credit",
		Installments:      12,
		Provider:          &provider,
		TransactionRef:    &transactionRef,
		AuthorizationCode: &authorizationCode,
	}})
	if err != nil {
		t.Fatalf("expected credit installments and metadata to be valid, got %v", err)
	}
}

func TestValidateSalePaymentSemanticsAllowsSingleInstallmentDigitalPayment(t *testing.T) {
	err := validateSalePaymentSemantics([]SalePaymentRequest{{
		Method:       "debit",
		Installments: 1,
	}})
	if err != nil {
		t.Fatalf("expected single-installment debit payment to be valid, got %v", err)
	}
}

func newSalesServiceFixture(stock platform.Quantity) (*SalesService, *fakeSalesRepo, *fakeInventoryRepo, *fakeProductsRepo) {
	salesRepo := &fakeSalesRepo{results: map[string]idemResult{}}
	fakeTxUnlock = salesRepo.mu.Unlock
	invRepo := &fakeInventoryRepo{stock: stock}
	productsRepo := &fakeProductsRepo{products: map[string]inv.Product{
		"prod-1": {ID: "prod-1", Active: true, PriceCash: platform.NewMoneyCents(1000), CostPrice: platform.NewMoneyCents(600)},
	}}
	svc := NewSalesService(config.Config{}, fakeUOW{}, salesRepo, invRepo, fakeFinanceRepo{}, fakeCashRepo{}, productsRepo, nil, nil, validator.New(), nil)
	return svc, salesRepo, invRepo, productsRepo
}

type fakeUOW struct{}

var fakeTxUnlock func()

func (fakeUOW) Begin(context.Context) (db.Tx, error) {
	return &fakeTx{unlock: fakeTxUnlock}, nil
}

type fakeTx struct {
	once   sync.Once
	unlock func()
}

func (*fakeTx) Exec(context.Context, string, ...any) (pgconn.CommandTag, error) {
	return pgconn.CommandTag{}, nil
}
func (*fakeTx) Query(context.Context, string, ...any) (pgx.Rows, error) { return nil, nil }
func (*fakeTx) QueryRow(context.Context, string, ...any) pgx.Row        { return fakeRow{} }
func (t *fakeTx) Commit(context.Context) error {
	t.once.Do(func() {
		if t.unlock != nil {
			t.unlock()
		}
	})
	return nil
}
func (t *fakeTx) Rollback(context.Context) error {
	t.once.Do(func() {
		if t.unlock != nil {
			t.unlock()
		}
	})
	return nil
}

type fakeRow struct{}

func (fakeRow) Scan(...any) error { return pgx.ErrNoRows }

type idemResult struct {
	saleID      string
	total       platform.Money
	requestHash string
}

type fakeSalesRepo struct {
	mu               sync.Mutex
	insertedItems    []sales.SaleItem
	insertedPayments []sales.Payment
	insertedSales    []sales.Sale
	insertSaleCount  int
	results          map[string]idemResult
}

func (r *fakeSalesRepo) InsertSale(_ context.Context, _ db.DBTX, _ string, sale sales.Sale) (string, error) {
	r.insertedSales = append(r.insertedSales, sale)
	r.insertSaleCount++
	return "sale-1", nil
}
func (r *fakeSalesRepo) InsertItem(_ context.Context, _ db.DBTX, _ string, it sales.SaleItem) error {
	r.insertedItems = append(r.insertedItems, it)
	return nil
}
func (r *fakeSalesRepo) InsertPayment(_ context.Context, _ db.DBTX, _ string, payment sales.Payment) error {
	r.insertedPayments = append(r.insertedPayments, payment)
	return nil
}
func (r *fakeSalesRepo) GetSale(context.Context, string, string) (sales.Sale, []sales.SaleItem, []sales.Payment, error) {
	return sales.Sale{}, nil, nil, nil
}
func (r *fakeSalesRepo) ListSales(context.Context, string, int, int) ([]sales.Sale, int, error) {
	return nil, 0, nil
}
func (r *fakeSalesRepo) CancelSale(context.Context, db.DBTX, string, string, string) error {
	return nil
}
func (r *fakeSalesRepo) GetSaleForUpdate(context.Context, db.DBTX, string, string) (sales.Sale, []sales.SaleItem, []sales.Payment, error) {
	return sales.Sale{}, nil, nil, nil
}
func (r *fakeSalesRepo) HasInvoiceForSale(context.Context, db.DBTX, string, string) (bool, error) {
	return false, nil
}
func (r *fakeSalesRepo) HasReturnsForSale(context.Context, db.DBTX, string, string) (bool, error) {
	return false, nil
}
func (r *fakeSalesRepo) LockIdempotencyKey(context.Context, db.DBTX, string, string, string) error {
	r.mu.Lock()
	return nil
}
func (r *fakeSalesRepo) GetIdempotencyResult(_ context.Context, _ db.DBTX, _, operation, key string) (string, platform.Money, string, bool, error) {
	res, ok := r.results[operation+":"+key]
	return res.saleID, res.total, res.requestHash, ok, nil
}
func (r *fakeSalesRepo) SaveIdempotencyResult(_ context.Context, _ db.DBTX, _, operation, key, requestHash, saleID string, total platform.Money) error {
	if _, exists := r.results[operation+":"+key]; exists {
		return common.ErrConflict
	}
	r.results[operation+":"+key] = idemResult{saleID: saleID, total: total, requestHash: requestHash}
	return nil
}

type fakeInventoryRepo struct {
	stock platform.Quantity
}

func (r *fakeInventoryRepo) EnsureBalanceRow(context.Context, db.DBTX, string, string) error {
	return nil
}
func (r *fakeInventoryRepo) EnsureBalanceRows(context.Context, db.DBTX, string, []string) error {
	return nil
}
func (r *fakeInventoryRepo) GetBalanceForUpdate(context.Context, db.DBTX, string, string) (inv.InventoryBalance, error) {
	return inv.InventoryBalance{ProductID: "prod-1", QtyOnHand: r.stock}, nil
}
func (r *fakeInventoryRepo) GetBalancesForUpdate(context.Context, db.DBTX, string, []string) (map[string]inv.InventoryBalance, error) {
	return map[string]inv.InventoryBalance{"prod-1": {ProductID: "prod-1", QtyOnHand: r.stock}}, nil
}
func (r *fakeInventoryRepo) UpdateBalance(_ context.Context, _ db.DBTX, _, _ string, qty platform.Quantity) error {
	r.stock = qty
	return nil
}
func (r *fakeInventoryRepo) InsertMovement(context.Context, db.DBTX, string, inv.InventoryMovement) error {
	return nil
}

type fakeProductsRepo struct {
	products map[string]inv.Product
}

func (r *fakeProductsRepo) GetManyByIDs(context.Context, db.DBTX, string, []string) (map[string]inv.Product, error) {
	return r.products, nil
}

type fakeCashRepo struct{}

func (fakeCashRepo) EnsureDefaultRegister(context.Context, string) (string, error) {
	return "reg-1", nil
}
func (fakeCashRepo) OpenSession(context.Context, db.DBTX, string, string, string, platform.Money, *string) (string, error) {
	return "cash-1", nil
}
func (fakeCashRepo) CloseSession(context.Context, db.DBTX, string, string, string, platform.Money, platform.Money, *string) error {
	return nil
}
func (fakeCashRepo) GetSession(context.Context, db.DBTX, string, string) (sales.CashSession, error) {
	return sales.CashSession{ID: "cash-1", Status: "open", OpeningAmount: 0}, nil
}
func (fakeCashRepo) GetOpenSession(context.Context, string) (sales.CashSession, error) {
	return sales.CashSession{ID: "cash-1", Status: "open", OpeningAmount: 0}, nil
}
func (fakeCashRepo) InsertMovement(context.Context, db.DBTX, string, string, string, string, platform.Money, *string) (string, error) {
	return "movement-1", nil
}
func (fakeCashRepo) SumPaymentsByMethod(context.Context, db.DBTX, string, string) (map[string]platform.Money, error) {
	return map[string]platform.Money{}, nil
}
func (fakeCashRepo) SumMovements(context.Context, db.DBTX, string, string) (platform.Money, platform.Money, error) {
	return 0, 0, nil
}
func (fakeCashRepo) SaveReconciliation(context.Context, db.DBTX, string, string, map[string]platform.Money, map[string]platform.Money) error {
	return nil
}

type fakeFinanceRepo struct{}

func (fakeFinanceRepo) InsertLedgerEntry(context.Context, db.DBTX, string, fin.LedgerEntry, *string) (string, error) {
	return "ledger-1", nil
}
func (fakeFinanceRepo) LockIdempotencyKey(context.Context, db.DBTX, string, string, string) error {
	return nil
}
func (fakeFinanceRepo) GetIdempotencyResult(context.Context, db.DBTX, string, string, string) (string, string, string, *platform.Money, bool, error) {
	return "", "", "", nil, false, nil
}
func (fakeFinanceRepo) SaveIdempotencyResult(context.Context, db.DBTX, string, string, string, string, string, string, *platform.Money) error {
	return nil
}

// Tender and change must never inflate revenue; idempotency covers the tender.
func TestCreateAndFinalizeRecordsCashTenderAndChange(t *testing.T) {
	svc, repo, _, _ := newSalesServiceFixture(platform.NewQuantityMilli(10_000))
	received := platform.NewMoneyCents(2000)
	req := SaleCreateRequest{
		CashSessionID: "cash-1",
		Items:         []SaleItemRequest{{ProductID: "prod-1", Qty: platform.NewQuantityMilli(1_000)}},
		Payments:      []SalePaymentRequest{{Method: "cash", Amount: platform.NewMoneyCents(1000), CashReceived: &received}},
	}
	_, total, created, err := svc.CreateAndFinalize(context.Background(), "tenant-1", "user-1", "tender-key", req)
	if err != nil || !created || total.Cents() != 1000 {
		t.Fatalf("sale total/creation: %v, %v, %d", err, created, total.Cents())
	}
	if len(repo.insertedPayments) != 1 || repo.insertedPayments[0].Amount.Cents() != 1000 {
		t.Fatalf("cash receipt must not increase booked payment: %+v", repo.insertedPayments)
	}
	payment := repo.insertedPayments[0]
	if payment.CashReceived == nil || payment.CashReceived.Cents() != 2000 ||
		payment.CashChange == nil || payment.CashChange.Cents() != 1000 {
		t.Fatalf("cash tender/change not persisted: %+v", payment)
	}
	_, _, created, err = svc.CreateAndFinalize(context.Background(), "tenant-1", "user-1", "tender-key", req)
	if err != nil || created || len(repo.insertedPayments) != 1 {
		t.Fatalf("replay duplicated payment: %v / %v / %d", err, created, len(repo.insertedPayments))
	}
	other := platform.NewMoneyCents(2100)
	req.Payments[0].CashReceived = &other
	_, _, _, err = svc.CreateAndFinalize(context.Background(), "tenant-1", "user-1", "tender-key", req)
	if !errors.Is(err, common.ErrConflict) {
		t.Fatalf("changed tender with same key must conflict: %v", err)
	}
}

func TestCashTenderValidation(t *testing.T) {
	amount, less, zero := platform.NewMoneyCents(1000), platform.NewMoneyCents(999), platform.NewMoneyCents(0)
	for _, tc := range []struct {
		name     string
		method   string
		received *platform.Money
		invalid  bool
	}{
		{"exact cash", "cash", &amount, false},
		{"insufficient", "cash", &less, true},
		{"zero", "cash", &zero, true},
		{"pix tender", "pix", &amount, true},
		{"legacy cash", "cash", nil, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			err := validateSalePaymentSemantics([]SalePaymentRequest{{
				Method: tc.method, Amount: amount, CashReceived: tc.received, Installments: 1,
			}})
			if (err != nil) != tc.invalid {
				t.Fatalf("unexpected validation error %v (invalid=%v)", err, tc.invalid)
			}
		})
	}
}

func TestExpectedPriceRejectsDriftAndPreservesReplay(t *testing.T) {
	svc, repo, stock, products := newSalesServiceFixture(platform.NewQuantityMilli(10_000))
	ctx := context.Background()
	expected := platform.NewMoneyCents(1000)
	req := SaleCreateRequest{
		CashSessionID: "cash-1",
		Items:         []SaleItemRequest{{ProductID: "prod-1", Qty: platform.NewQuantityMilli(1000), ExpectedUnitPrice: &expected}},
		Payments:      []SalePaymentRequest{{Method: "cash", Amount: expected}},
	}
	product := products.products["prod-1"]
	product.PriceCash = platform.NewMoneyCents(1200)
	products.products["prod-1"] = product
	if id, _, created, err := svc.CreateAndFinalize(ctx, "tenant-1", "user-1", "drift-key", req); !errors.Is(err, common.ErrPriceChanged) || id != "" || created {
		t.Fatalf("price drift: id=%q created=%v err=%v", id, created, err)
	}
	if repo.insertSaleCount != 0 || len(repo.insertedPayments) != 0 || len(repo.results) != 0 || stock.stock.Milli() != 10_000 {
		t.Fatal("rejected price drift mutated sale, payment, idempotency or stock")
	}
	product.PriceCash = expected
	products.products["prod-1"] = product
	id, total, created, err := svc.CreateAndFinalize(ctx, "tenant-1", "user-1", "drift-key", req)
	if err != nil || !created || total != expected {
		t.Fatalf("matching price: %v %v %v", total, created, err)
	}
	product.PriceCash = platform.NewMoneyCents(1200)
	products.products["prod-1"] = product
	replayID, replayTotal, created, err := svc.CreateAndFinalize(ctx, "tenant-1", "user-1", "drift-key", req)
	if err != nil || created || replayID != id || replayTotal != total {
		t.Fatalf("committed replay after price change: %q %v %v %v", replayID, replayTotal, created, err)
	}
	changed := product.PriceCash
	req.Items[0].ExpectedUnitPrice = &changed
	if _, _, _, err := svc.CreateAndFinalize(ctx, "tenant-1", "user-1", "drift-key", req); !errors.Is(err, common.ErrConflict) {
		t.Fatalf("altered snapshot under committed key: %v", err)
	}
	if repo.insertSaleCount != 1 || stock.stock.Milli() != 9000 {
		t.Fatal("unexpected duplicate sale or stock debit")
	}
}

func TestLegacyPriceHashCompatibility(t *testing.T) {
	req := SaleCreateRequest{
		CashSessionID: "cash-1",
		Items:         []SaleItemRequest{{ProductID: "prod-1", Qty: platform.NewQuantityMilli(1000)}},
		Payments:      []SalePaymentRequest{{Method: "cash", Amount: platform.NewMoneyCents(1000), Installments: 1}},
	}
	legacy, err := saleRequestHash(req)
	if err != nil {
		t.Fatal(err)
	}
	ignored := platform.NewMoneyCents(1)
	req.Items[0].UnitPrice = &ignored
	if hash, err := saleRequestHash(req); err != nil || hash != legacy {
		t.Fatalf("deprecated field changed legacy hash: %v", err)
	}
	req.Items[0].ExpectedUnitPrice = &ignored
	if hash, err := saleRequestHash(req); err != nil || hash == legacy {
		t.Fatalf("new assertion must be bound to idempotency: %v", err)
	}
}
