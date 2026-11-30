import { expect, test } from '@playwright/test'

test('PDV amount arithmetic matches integer-cent backend line rounding', async ({ page }) => {
  await page.goto('/login')
  const amounts = await page.evaluate(async () => {
    const { saleLineCents, saleTotalCents, quantityMilli } = await import('/src/lib/saleAmounts.ts')
    const line = (unit_price: number, qty: number, discount_value = 0) => ({ unit_price, qty, discount_value })
    return {
      halfCent: saleLineCents(line(1, 0.005)),
      separateLines: saleTotalCents([line(1, 0.005), line(1, 0.005)], 0),
      groupedLine: saleTotalCents([line(1, 0.01)], 0),
      discount: saleTotalCents([line(1, 0.005), line(1, 0.005)], 0.01),
      lineDiscount: saleLineCents(line(1, 0.005, 0.01)),
      belowHalf: saleLineCents(line(1, 0.004)),
      invalidQty: quantityMilli(0.0005),
      validQty: quantityMilli(0.005),
      invalidMoney: saleTotalCents([line(1, 1)], 0.001),
      negativeLine: saleLineCents(line(1, 1, 2)),
      overflow: saleLineCents(line(9999999999.99, 2)),
      subtotalOverflow: saleTotalCents([line(9999999999.99, 1), line(1, 1)], 1),
      exactLarge: saleLineCents(line(9999999999.99, 0.999)),
    }
  })
  expect(amounts).toEqual({
    halfCent: 1, separateLines: 2, groupedLine: 1, discount: 1, lineDiscount: 0,
    belowHalf: 0, invalidQty: null, validQty: 5, invalidMoney: null,
    negativeLine: null, overflow: null, subtotalOverflow: null, exactLarge: 998999999999,
  })
})
