export function resolvePublicBrandName(value?: string): string {
  const configured = value?.trim()
  return configured && configured.length <= 48 ? configured : 'Esterium ERP'
}
