import assert from 'node:assert/strict'
import { resolvePublicBrandName } from '../src/lib/brand-name.ts'

assert.equal(resolvePublicBrandName(), 'Esterium ERP')
assert.equal(resolvePublicBrandName(''), 'Esterium ERP')
assert.equal(resolvePublicBrandName('  '), 'Esterium ERP')
assert.equal(resolvePublicBrandName('  Esterium CI  '), 'Esterium CI')
assert.equal(resolvePublicBrandName('x'.repeat(48)), 'x'.repeat(48))
assert.equal(resolvePublicBrandName('x'.repeat(49)), 'Esterium ERP')
console.log('PASS: public brand trim, fallback and historical 48-code-unit limit')
