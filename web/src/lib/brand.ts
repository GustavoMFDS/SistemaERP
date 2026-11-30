import { resolvePublicBrandName } from './brand-name.ts'

export const APP_BRAND_NAME = resolvePublicBrandName(import.meta.env.VITE_APP_BRAND_NAME)
