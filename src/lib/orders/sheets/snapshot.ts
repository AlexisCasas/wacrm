import type { ItemInput, OrderInput } from './layout'

// The sales snapshot taken at confirmation (table order_sheet_snapshots). When it exists it IS the order as far as the sheet is concerned:
// later Logistics edits of the header or the lines never reach the export, its retries or the reconciliation.
export interface SheetSnapshot { order_id: string; order_data: OrderInput; items: ItemInput[] }
export const SNAPSHOT_COLUMNS = 'order_id, order_data, items'

// No snapshot (order confirmed before the snapshot existed): the live order and lines, as before.
export function soldAs<O extends OrderInput>(live: O, liveItems: ItemInput[], snapshot: SheetSnapshot | undefined): { order: O; items: ItemInput[] } {
  if (!snapshot) return { order: live, items: liveItems }
  return { order: { ...live, ...snapshot.order_data }, items: snapshot.items }
}
