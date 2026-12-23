// A small in-memory stand-in for the parts of supabase-js this feature uses. Test support only.
export type Row = Record<string, unknown>

export function fakeDb(tables: Record<string, Row[]> = {}) {
  const files = new Map<string, Uint8Array>()
  const errors: Record<string, { code: string; message: string } | undefined> = {}
  let sequence = 0
  const rows = (name: string) => (tables[name] ??= [])

  function from(name: string) {
    const filters: ((r: Row) => boolean)[] = []
    let op: 'select' | 'insert' | 'update' | 'delete' = 'select'
    let payload: Row = {}
    let max = Infinity
    let sort: { column: string; ascending: boolean } | null = null
    const run = () => {
      const error = errors[`${op}:${name}`]
      if (error) return { data: null, error }
      if (op === 'insert') {
        const row = { id: `00000000-0000-4000-8000-${String(++sequence).padStart(12, '0')}`, version: 1, status: 'scheduled', ...payload }
        rows(name).push(row)
        return { data: [row], error: null }
      }
      let hit = rows(name).filter((r) => filters.every((f) => f(r)))
      if (op === 'update') hit.forEach((r) => Object.assign(r, payload))
      if (op === 'delete') tables[name] = rows(name).filter((r) => !hit.includes(r))
      if (sort) {
        const { column, ascending } = sort
        hit = [...hit].sort((a, b) => String(a[column]).localeCompare(String(b[column])) * (ascending ? 1 : -1))
      }
      return { data: hit.slice(0, max).map((r) => ({ ...r })), error: null }
    }
    const one = () => {
      const result = run()
      return Promise.resolve({ data: result.data?.[0] ?? null, error: result.error })
    }
    const query = {
      select: () => query,
      insert: (row: Row) => { op = 'insert'; payload = row; return query },
      update: (row: Row) => { op = 'update'; payload = row; return query },
      delete: () => { op = 'delete'; return query },
      eq: (c: string, v: unknown) => { filters.push((r) => r[c] === v); return query },
      in: (c: string, v: unknown[]) => { filters.push((r) => v.includes(r[c])); return query },
      lte: (c: string, v: string) => { filters.push((r) => String(r[c]) <= v); return query },
      order: (column: string, o?: { ascending?: boolean }) => { sort = { column, ascending: o?.ascending !== false }; return query },
      limit: (n: number) => { max = n; return query },
      single: one,
      maybeSingle: one,
      then: <T>(resolve: (v: ReturnType<typeof run>) => T) => Promise.resolve(run()).then(resolve),
    }
    return query
  }

  const storage = {
    from: (bucket: string) => ({
      upload: async (path: string, bytes: Uint8Array) => { files.set(`${bucket}/${path}`, bytes); return { error: null } },
      download: async (path: string) => {
        const bytes = files.get(`${bucket}/${path}`)
        return bytes ? { data: new Blob([bytes as unknown as BlobPart]), error: null } : { data: null, error: { message: 'missing' } }
      },
      remove: async (paths: string[]) => { paths.forEach((p) => files.delete(`${bucket}/${p}`)); return { error: null } },
      getPublicUrl: (path: string) => ({ data: { publicUrl: `https://storage.test/storage/v1/object/public/${bucket}/${path}` } }),
    }),
  }

  const rpcResults: Record<string, (args: Row) => { data: unknown; error: { code: string } | null }> = {}
  const rpc = async (name: string, args: Row) => rpcResults[name]?.(args) ?? { data: null, error: { code: 'PGRST202' } }

  // eslint-disable-next-line @typescript-eslint/no-explicit-any
  return { db: { from, storage, rpc } as any, tables, files, errors, rpcResults }
}
