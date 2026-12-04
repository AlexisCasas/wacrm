import { NextResponse } from "next/server";
import { getCurrentAccount, toErrorResponse } from "@/lib/auth/account";
import { resolveConfirmedOrdersAccess } from "@/lib/orders/confirmed-orders";

// Narrow, session-scoped lookup only. Never return the DNI or order/customer details.
// Commercial cannot read confirmed orders under the existing access contract.
export async function POST(request: Request) {
  try {
    if (request.headers.get("sec-fetch-site") === "cross-site") {
      return NextResponse.json({ error: "forbidden" }, { status: 403 });
    }
    const origin = request.headers.get("origin");
    const host = request.headers.get("x-forwarded-host") || new URL(request.url).host;
    if (origin && new URL(origin).host !== host) {
      return NextResponse.json({ error: "forbidden" }, { status: 403 });
    }
    if (!request.headers.get("content-type")?.toLowerCase().startsWith("application/json")) {
      return NextResponse.json({ error: "invalid_content_type" }, { status: 415 });
    }
    const raw = await request.text();
    if (raw.length > 512) return NextResponse.json({ error: "invalid_request" }, { status: 400 });
    let body: unknown;
    try { body = JSON.parse(raw); } catch { return NextResponse.json({ error: "invalid_request" }, { status: 400 }); }
    const dni = body && typeof body === "object" && !Array.isArray(body) && "dni" in body
      ? (body as { dni: unknown }).dni : null;
    if (typeof dni !== "string" || !/^\d{8}$/.test(dni)) {
      return NextResponse.json({ error: "invalid_dni" }, { status: 400 });
    }

    const ctx = await getCurrentAccount();
    const access = await resolveConfirmedOrdersAccess(ctx);
    if (access.kind !== "ok") return NextResponse.json({ error: "forbidden" }, { status: 403 });

    let query = ctx.supabase.from("order_confirmations")
      .select("contact_id, conversation_id")
      .eq("account_id", ctx.accountId)
      .eq("dni", dni)
      .order("confirmed_at", { ascending: false })
      .limit(51);
    if (access.visibleFrom) query = query.gte("confirmed_at", access.visibleFrom);
    const { data, error } = await query;
    if (error) {
      console.error("[inbox] confirmed DNI lookup failed", { code: error.code });
      return NextResponse.json({ error: "lookup_failed" }, { status: 500 });
    }
    const rows = (data ?? []).slice(0, 50);
    return NextResponse.json({
      contact_ids: Array.from(new Set(rows.map((row) => row.contact_id).filter((id): id is string => typeof id === "string"))),
      conversation_ids: Array.from(new Set(rows.map((row) => row.conversation_id).filter((id): id is string => typeof id === "string"))),
      orders_found: rows.length,
      truncated: (data?.length ?? 0) > 50,
    }, { headers: { "Cache-Control": "no-store, private" } });
  } catch (error) {
    return toErrorResponse(error);
  }
}
