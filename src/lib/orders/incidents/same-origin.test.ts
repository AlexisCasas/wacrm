import { describe, expect, it, vi } from 'vitest'

import { refuseCrossOrigin, trustedOrigin } from './same-origin'

const env = { NEXT_PUBLIC_SITE_URL: 'https://crm.example.com' }
const request = (headers: Record<string, string>) => new Request('http://internal/api', { method: 'POST', body: '{}', headers })
const json = { origin: 'https://crm.example.com', 'content-type': 'application/json' }
const verdict = (headers: Record<string, string>, config: Record<string, string | undefined> = env) => {
  const res = refuseCrossOrigin(request(headers), config)
  return res ? res.status : 'accepted'
}

describe('trusted origin: server configuration only', () => {
  it.each([
    ['https://crm.example.com', 'https://crm.example.com'],
    ['https://CRM.Example.com/', 'https://crm.example.com'],
    ['https://crm.example.com:443/base', 'https://crm.example.com'],
    ['http://127.0.0.1:3000', 'http://127.0.0.1:3000'],
  ])('%s -> %s', (raw, origin) => expect(trustedOrigin({ NEXT_PUBLIC_SITE_URL: raw })).toBe(origin))

  it.each([undefined, '', '   ', 'crm.example.com', 'ftp://crm.example.com', 'javascript:alert(1)'])('%j is no origin: everything is refused', (raw) => {
    expect(trustedOrigin({ NEXT_PUBLIC_SITE_URL: raw })).toBeNull()
    const log = vi.spyOn(console, 'error').mockImplementation(() => {})
    expect(verdict(json, { NEXT_PUBLIC_SITE_URL: raw })).toBe(403)
    log.mockRestore()
  })
})

describe('who may change an incident', () => {
  it.each([
    ['the application itself', json],
    ['with a charset', { ...json, 'content-type': 'Application/JSON; charset=utf-8' }],
    ['with Fetch Metadata same-origin', { ...json, 'sec-fetch-site': 'same-origin' }],
  ])('accepts %s', (_name, headers) => expect(verdict(headers)).toBe('accepted'))

  it.each<[string, Record<string, string>, number]>([
    ['another domain', { ...json, origin: 'https://attacker.example' }, 403],
    ['a sibling subdomain', { ...json, origin: 'https://other.example.com' }, 403],
    ['the parent domain', { ...json, origin: 'https://example.com' }, 403],
    ['a suffix trick', { ...json, origin: 'https://crm.example.com.attacker.example' }, 403],
    ['plain http', { ...json, origin: 'http://crm.example.com' }, 403],
    ['another port', { ...json, origin: 'https://crm.example.com:8443' }, 403],
    ['an opaque origin', { ...json, origin: 'null' }, 403],
    ['two origins', { ...json, origin: 'https://crm.example.com, https://attacker.example' }, 403],
    ['no Origin at all', { 'content-type': 'application/json' }, 403],
    ['no Origin, even if Fetch Metadata says same-origin', { 'content-type': 'application/json', 'sec-fetch-site': 'same-origin' }, 403],
    ['Fetch Metadata cross-site', { ...json, 'sec-fetch-site': 'cross-site' }, 403],
    ['Fetch Metadata same-site from another origin', { ...json, origin: 'https://other.example.com', 'sec-fetch-site': 'same-site' }, 403],
    ['Fetch Metadata same-site with our origin', { ...json, 'sec-fetch-site': 'same-site' }, 403],
    ['Fetch Metadata none', { ...json, 'sec-fetch-site': 'none' }, 403],
    ['a forged Host / X-Forwarded-Host', { ...json, origin: 'https://attacker.example', host: 'attacker.example', 'x-forwarded-host': 'attacker.example' }, 403],
    ['a Referer instead of Origin', { 'content-type': 'application/json', referer: 'https://crm.example.com/x' }, 403],
    ['text/plain carrying JSON', { ...json, 'content-type': 'text/plain' }, 415],
    ['a form encoding', { ...json, 'content-type': 'application/x-www-form-urlencoded' }, 415],
    ['multipart', { ...json, 'content-type': 'multipart/form-data; boundary=x' }, 415],
    ['a look-alike type', { ...json, 'content-type': 'application/jsonx' }, 415],
  ])('refuses %s', (_name, headers, status) => expect(verdict(headers)).toBe(status))
})
