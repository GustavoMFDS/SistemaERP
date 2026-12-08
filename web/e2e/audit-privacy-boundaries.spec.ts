import { expect, test } from '@playwright/test'

test('audit rejects invalid filters and privacy rejects malformed or missing requests', async ({ page }) => {
  await page.goto('/login')
  await page.getByLabel('E-mail').fill('admin@sistema.local')
  await page.getByLabel('Senha', { exact: true }).fill('admin123')
  await page.getByRole('button', { name: 'Entrar' }).click()
  await expect(page).toHaveURL(/\/home$/)

  const statuses = await page.evaluate(async () => {
    const { APIError, apiJson } = await import('/src/lib/api.ts')
    async function status(path: string, method = 'GET') {
      try {
        await apiJson(path, { method })
        return 200
      } catch (error) {
        if (error instanceof APIError) return error.status
        throw error
      }
    }
    async function postStatus(path: string, body: object) {
      try {
        await apiJson(path, { method: 'POST', body: JSON.stringify(body) })
        return 200
      } catch (error) {
        if (error instanceof APIError) return error.status
        throw error
      }
    }
    const missing = crypto.randomUUID()
    return {
      unidentifiedConsent: await postStatus('/api/v1/privacy/consents', { subject_type: 'customer', purpose: 'synthetic', consent_text_version: 'v1', source: 'ci' }),
      customerBlock: await postStatus('/api/v1/privacy/requests', { subject_type: 'customer', request_type: 'blocking', requester_email: 'synthetic@example.invalid' }),
      actor: await status('/api/v1/audit/logs?actor_user_id=not-a-uuid'),
      timestamp: await status('/api/v1/audit/logs?from=not-a-timestamp'),
      reverse: await status('/api/v1/audit/logs?from=2026-01-02T00:00:00Z&to=2026-01-01T00:00:00Z'),
      equal: await status('/api/v1/audit/logs?from=2026-01-01T03:00:00Z&to=2026-01-01T00:00:00-03:00'),
      exportMalformed: await status('/api/v1/privacy/requests/not-a-uuid/export', 'POST'),
      blockMalformed: await status('/api/v1/privacy/requests/not-a-uuid/block', 'POST'),
      anonymizeMalformed: await status('/api/v1/privacy/requests/not-a-uuid/anonymize', 'POST'),
      getMissing: await status('/api/v1/privacy/requests/' + missing),
      exportMissing: await status('/api/v1/privacy/requests/' + missing + '/export', 'POST'),
    }
  })
  expect(statuses).toEqual({
    unidentifiedConsent: 422, customerBlock: 422,
    actor: 422, timestamp: 422, reverse: 422, equal: 200,
    exportMalformed: 422, blockMalformed: 422, anonymizeMalformed: 422,
    getMissing: 404, exportMissing: 404,
  })
})
