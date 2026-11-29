import type { SupabaseClient } from '@supabase/supabase-js'

import {
  isFinancialStatus,
  isOrderUiStatus,
  type FinancialFilter,
  type FinancialStatus,
  type OrderUiStatus,
} from '@/lib/orders/order-state'

// Inbox side of the logistics + Cobranza read model (migration 20261206000002). Everything is resolved by the database with the CALLER's session
// (SECURITY INVOKER + RLS + order_logistics_access): no service role, no per-conversation query, no phone / DNI.

/** What a chat shows under its last message: the state and the Cobranza status of its representative confirmed order. */
export interface OrderChip {
  status: OrderUiStatus
  financial: FinancialStatus | null
}

export type OrderStateFilter = 'all' | OrderUiStatus
export type OrderFinancialFilter = 'all' | FinancialFilter

/** Ids per request: the list endpoint caps an un-ranged response, and 500 uuids keep the JSON body small. */
export const CHIP_BATCH_SIZE = 500

export function orderFiltersActive(state: OrderStateFilter, financial: OrderFinancialFilter): boolean {
  return state !== 'all' || financial !== 'all'
}

/** RPC arguments of the server-side conversation set for the active filters (NULL = no restriction on that axis). */
export function orderFilterRpcArgs(accountId: string, state: OrderStateFilter, financial: OrderFinancialFilter) {
  return {
    p_account_id: accountId,
    p_status: state === 'all' ? null : state,
    p_financial: financial === 'all' ? null : financial,
  }
}

/** Whether a chip satisfies the active filters; same semantics as inbox_conversations_by_order_state ("balance" = unpaid or partially paid). */
export function chipMatchesFilters(chip: OrderChip | undefined, state: OrderStateFilter, financial: OrderFinancialFilter): boolean {
  if (!chip) return false
  if (state !== 'all' && chip.status !== state) return false
  if (financial === 'all') return true
  if (chip.financial === null) return false
  return financial === 'balance' ? chip.financial === 'unpaid' || chip.financial === 'partially_paid' : chip.financial === financial
}

/** True when this caller works the logistics stage (flag ON + logistics/supervisor + agent+). Anyone else gets no filters and no chips. */
export async function canSeeOrderStates(supabase: SupabaseClient, accountId: string, signal?: AbortSignal): Promise<boolean> {
  const call = supabase.rpc('order_logistics_access', { p_account_id: accountId })
  const { data, error } = await (signal ? call.abortSignal(signal) : call)
  return !error && data === true
}

/**
 * Chips for a set of conversations in ceil(n / CHIP_BATCH_SIZE) requests (never one per row). Conversations without a confirmed order are simply
 * absent from the result. Throws on a database error so the caller can keep the chips it already has instead of showing a partial truth.
 */
export async function fetchOrderChips(
  supabase: SupabaseClient,
  accountId: string,
  conversationIds: readonly string[],
  signal?: AbortSignal,
): Promise<Map<string, OrderChip>> {
  const chips = new Map<string, OrderChip>()
  for (let from = 0; from < conversationIds.length; from += CHIP_BATCH_SIZE) {
    const call = supabase.rpc('inbox_conversation_order_states', {
      p_account_id: accountId,
      p_conversation_ids: conversationIds.slice(from, from + CHIP_BATCH_SIZE),
    })
    const { data, error } = await (signal ? call.abortSignal(signal) : call)
    if (error) throw error
    for (const row of (data ?? []) as Array<{ conversation_id: string; ui_status: string; financial_status: string | null }>) {
      if (!isOrderUiStatus(row.ui_status)) continue
      chips.set(row.conversation_id, {
        status: row.ui_status,
        financial: isFinancialStatus(row.financial_status) ? row.financial_status : null,
      })
    }
  }
  return chips
}
