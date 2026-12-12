// Shared pure contract: decimal strings, never trust client-calculated monetary amounts.
export type CloseSnapshot = { ok: true; total: string; paid: string; balance: string; currency: 'PEN'; version: number; generation?: number }
export type CloseIntent = { request_key: string; total: string; paid: string; version: number; confirm_collected: boolean; declared_paid_at: string | null; generation?: number }
const decimal = (v: unknown): v is string => typeof v === 'string' && /^(0|[1-9][0-9]{0,9})\.[0-9]{2}$/.test(v)
const version = (v: unknown): v is number => typeof v === 'number' && Number.isSafeInteger(v) && v >= 1 && v <= 2147483647
export const isGeneration = (v: unknown): v is number => typeof v === 'number' && Number.isSafeInteger(v) && v >= 0 && v <= 2147483646
const uuid = (v: unknown): v is string => typeof v === 'string' && /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(v)
const record = (v: unknown): v is Record<string, unknown> => !!v && typeof v === 'object' && !Array.isArray(v)
export function isSnapshot(v: unknown): v is CloseSnapshot {
  return record(v) && v.ok === true && decimal(v.total) && decimal(v.paid) && decimal(v.balance) && v.currency === 'PEN' && version(v.version) && (v.generation === undefined || isGeneration(v.generation))
}
export function declaredTime(value: string): string | null {
  if (!/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}$/.test(value)) return null
  const utc = new Date(value + ':00Z')
  if (!Number.isFinite(utc.getTime()) || utc.toISOString().slice(0,16) !== value) return null
  const iso = value + ':00-05:00'
  return Date.parse(iso) <= Date.now() ? iso : null
}
export function parseCloseIntent(v: unknown): CloseIntent | null {
  if (!record(v)) return null
  const keys=Object.keys(v).sort().join(',')
  if (keys !== 'confirm_collected,declared_paid_at,paid,request_key,total,version' && keys !== 'confirm_collected,declared_paid_at,generation,paid,request_key,total,version') return null
  if (v.generation !== undefined && !isGeneration(v.generation)) return null
  if (!uuid(v.request_key) || !decimal(v.total) || !decimal(v.paid) || !version(v.version) || typeof v.confirm_collected !== 'boolean') return null
  const date = v.declared_paid_at
  if (date !== null && (typeof date !== 'string' || date !== declaredTime(date.slice(0,16)))) return null
  return { request_key:v.request_key,total:v.total,paid:v.paid,version:v.version,confirm_collected:v.confirm_collected,declared_paid_at:date, ...(isGeneration(v.generation)?{generation:v.generation}:{}) }
}

export type ReopenIntent = { request_key:string; generation:number; reason:string }
export function parseReopenIntent(v:unknown):ReopenIntent|null {
 if(!record(v)||Object.keys(v).sort().join(',')!=='generation,reason,request_key'||!uuid(v.request_key)||!isGeneration(v.generation)||typeof v.reason!=='string')return null
 const reason=v.reason.trim()
 if(!reason||reason.length>500||/[\u0000-\u001f\u007f-\u009f]/.test(v.reason))return null
 return {request_key:v.request_key,generation:v.generation,reason}
}
