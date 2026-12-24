// Operational area of a member (PR-01 Comercial + Logistica). It is INDEPENDENT of the technical account role (owner/admin/agent/viewer):
// nothing here grants or removes a permission. Mirrors `operational_role_enum` in migration 20261121000000.

export type OperationalRole = "commercial" | "logistics" | "supervisor";

export const OPERATIONAL_ROLES: readonly OperationalRole[] = ["commercial", "logistics", "supervisor"] as const;

export function isOperationalRole(value: unknown): value is OperationalRole {
  return typeof value === "string" && (OPERATIONAL_ROLES as readonly string[]).includes(value);
}

/**
 * Which operational areas `caller` may assign to `target` (UI mirror of the SECURITY DEFINER RPC `set_member_operational_role`, migration
 * 20261126000000 — the RPC is the real authority, this only decides what to render). An empty list = read-only (no selector).
 *
 *  - owner/admin (`isAdmin`): commercial | logistics | supervisor (plus "unassigned" = null, handled by the caller), on any member. Being also a
 *    supervisor changes nothing.
 *  - operational supervisor who is not owner/admin: commercial | logistics (plus null) on a member that is NOT owner/admin and NOT currently a supervisor.
 *    Never `supervisor`, never an existing supervisor (another one or itself).
 *  - anyone else: nothing.
 */
export function assignableOperationalRoles(
  caller: { isAdmin: boolean; operationalRole: OperationalRole | null },
  target: { operationalRole: OperationalRole | null; accountRole?: string | null },
): readonly OperationalRole[] {
  if (caller.isAdmin) return OPERATIONAL_ROLES;
  if (caller.operationalRole !== "supervisor") return [];
  if (target.accountRole === "owner" || target.accountRole === "admin") return [];
  if (target.operationalRole === "supervisor") return [];
  return OPERATIONAL_ROLES.filter((r) => r !== "supervisor");
}

/**
 * WhatsApp Calling is distinct from messaging privileges. An account owner
 * or admin assigned to Commercial is NOT exempt from the operational area.
 * Missing or unknown roles always fail closed.
 */
export function canOperateWhatsAppCalling(
  accountRole: import('./roles').AccountRole | null | undefined,
  operationalRole: OperationalRole | null | undefined,
): boolean {
  return (accountRole === 'owner' || accountRole === 'admin' || accountRole === 'agent')
    && (operationalRole === 'logistics' || operationalRole === 'supervisor');
}

/**
 * Whether this member can receive incoming calls at all (which calls is
 * decided per call by `canReceiveIncomingCall`). Commercial answers incoming
 * calls only: it never dials, asks permission or sees Logistics calls.
 */
export function canAnswerWhatsAppCalls(
  accountRole: import('./roles').AccountRole | null | undefined,
  operationalRole: OperationalRole | null | undefined,
): boolean {
  return (accountRole === 'owner' || accountRole === 'admin' || accountRole === 'agent')
    && isOperationalRole(operationalRole);
}

/**
 * Per-call rule for an INCOMING call. `route` is the value stored on the call
 * when it started (whatsapp_call_sessions.inbound_route). Supervisor keeps
 * every call. An unrouted call (null/unknown) stays with Logistics, the
 * behaviour before routing existed.
 */
export function canReceiveIncomingCall(
  accountRole: import('./roles').AccountRole | null | undefined,
  operationalRole: OperationalRole | null | undefined,
  route: unknown,
): boolean {
  if (!canAnswerWhatsAppCalls(accountRole, operationalRole)) return false;
  if (operationalRole === 'supervisor') return true;
  return operationalRole === (route === 'commercial' ? 'commercial' : 'logistics');
}
