// Match Go platform.Money/Quantity and Sale.CalcularTotal: round each
// line's gross to cents (half away from zero), then subtract discounts.
// BigInt protects the intermediate product from Number precision loss.
type SaleAmountLine = { unit_price: number; qty: number; discount_value: number }

const MAX_MONEY = 999_999_999_999n
const MAX_QUANTITY = 99_999_999_999_999n

function scaled(value: number, scale: number, max: bigint): bigint | null {
  if (!Number.isFinite(value) || value < 0) return null
  const match = /^(\d+)(?:\.(\d+))?$/.exec(String(value))
  if (!match || (match[2]?.length ?? 0) > scale) return null
  const integer = BigInt(match[1] + (match[2] ?? '').padEnd(scale, '0'))
  return integer <= max ? integer : null
}

export function quantityMilli(value: number): number | null {
  const milli = scaled(value, 3, MAX_QUANTITY)
  return milli !== null && milli > 0n ? Number(milli) : null
}

function lineAmounts(line: SaleAmountLine) {
  const price = scaled(line.unit_price, 2, MAX_MONEY)
  const qty = scaled(line.qty, 3, MAX_QUANTITY)
  const discount = scaled(line.discount_value, 2, MAX_MONEY)
  if (price === null || price === 0n || qty === null || qty === 0n || discount === null) return null
  const gross = (price * qty + 500n) / 1000n
  if (gross > MAX_MONEY || discount > gross) return null
  return { gross, discount }
}

export function saleLineCents(line: SaleAmountLine): number | null {
  const amounts = lineAmounts(line)
  return amounts ? Number(amounts.gross - amounts.discount) : null
}

export function saleTotalCents(lines: SaleAmountLine[], saleDiscount: number): number | null {
  const discount = scaled(saleDiscount, 2, MAX_MONEY)
  if (discount === null) return null
  let subtotal = 0n
  let discounts = discount
  for (const line of lines) {
    const amounts = lineAmounts(line)
    if (!amounts) return null
    subtotal += amounts.gross
    discounts += amounts.discount
    if (subtotal > MAX_MONEY || discounts > MAX_MONEY) return null
  }
  const total = subtotal - discounts
  return total >= 0n ? Number(total) : null
}
