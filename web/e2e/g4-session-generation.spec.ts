import { expect, test } from '@playwright/test'

function token(sid: string | undefined, gen: number | undefined, suffix: string) {
  return 'fixture.' + Buffer.from(JSON.stringify({
    sub: 'user-a', tenant_id: 'tenant-a', sid, session_gen: gen,
    exp: Math.floor(Date.now() / 1000) + 900, jti: suffix,
  })).toString('base64url') + '.fixture'
}

for (const mode of ['same-family', 'other-family', 'other-generation', 'legacy-upgrade'] as const) {
  test('session generation retry fence: ' + mode, async ({ page }) => {
    const original = mode === 'legacy-upgrade' ? token(undefined, undefined, 'original') : token('family-a', 1, 'original')
    const renewed = token(mode === 'other-family' ? 'family-b' : 'family-a', mode === 'other-generation' ? 2 : 1, 'renewed')
    const headers: (string | undefined)[] = []
    await page.route('**/api/v1/**', async route => {
      const path = new URL(route.request().url()).pathname
      if (path.endsWith('/auth/refresh')) return route.fulfill({ json: { access_token: renewed } })
      if (path.endsWith('/session-fence-probe')) {
        headers.push(route.request().headers().authorization)
        return route.fulfill({ status: headers.length === 1 ? 401 : 200, json: {} })
      }
      return route.fulfill({ json: {} })
    })
    await page.goto('/login')
    const result = await page.evaluate(async initial => {
      const auth = await import('/src/lib/auth.ts')
      const api = await import('/src/lib/api.ts')
      auth.setToken(initial)
      auth.setCashSessionId('cash-a')
      let completed = true
      try { await api.apiJson('/api/v1/session-fence-probe', { method: 'POST', body: { fixture: true } }) }
      catch { completed = false }
      return { completed, persisted: localStorage.getItem('sistemaemgo:cashSession:v2:tenant-a%3Auser-a') }
    }, original)
    expect(result).toEqual({ completed: mode === 'same-family', persisted: 'cash-a' })
    expect(headers).toEqual(mode === 'same-family' ? ['Bearer ' + original, 'Bearer ' + renewed] : ['Bearer ' + original])
  })
}

for (const mode of ['same-family', 'other-family', 'other-generation'] as const) {
  test('late successful permission response: ' + mode, async ({ page }) => {
    const original = token('family-a', 1, 'original')
    const replacement = token(mode === 'other-family' ? 'family-b' : 'family-a', mode === 'other-generation' ? 2 : 1, 'replacement')
    let started = false
    let release!: () => void
    const pending = new Promise<void>(resolve => { release = resolve })
    await page.route('**/api/v1/**', async route => {
      if (new URL(route.request().url()).pathname.endsWith('/auth/me')) {
        started = true
        await pending
        return route.fulfill({ json: { permissions: ['fixture:read'] } })
      }
      return route.fulfill({ json: {} })
    })
    try {
      await page.goto('/login')
      const result = page.evaluate(async initial => {
        const auth = await import('/src/lib/auth.ts')
        const api = await import('/src/lib/api.ts')
        auth.setToken(initial)
        try { await api.apiJson('/api/v1/auth/me'); return true } catch { return false }
      }, original)
      await expect.poll(() => started).toBe(true)
      await page.evaluate(async value => (await import('/src/lib/auth.ts')).setToken(value), replacement)
      release()
      expect(await result).toBe(mode === 'same-family')
    } finally { release() }
  })
}
