import { NextResponse } from "next/server";
import { getCurrentAccount, toErrorResponse } from "@/lib/auth/account";
import { normalizeOrderDocumentSearch } from "@/lib/orders/document-search";
import { resolveConfirmedOrdersAccess } from "@/lib/orders/confirmed-orders";
import { visibleOrdersFilter } from '@/lib/orders/visible-orders'

// Narrow, session-scoped lookup only. Never return the DNI or order/customer details.
// Commercial cannot read confirmed orders under the existing access contract. Chat documents (ROS-02) have their own rule in the database.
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
    const rawDni = body && typeof body === "object" && !Array.isArray(body) && "dni" in body
      ? (body as { dni: unknown }).dni : null;
    const dni = normalizeOrderDocumentSearch(rawDni);
    if (dni === null) {
      return NextResponse.json({ error: "invalid_dni" }, { status: 400 });
    }

    const ctx = await getCurrentAccount();
    const access = await resolveConfirmedOrdersAccess(ctx);

    // ROS-02: documents the customer typed in the chat. The database decides who may ask (enabled account; owner, logistics or supervisor).
    const chat = await ctx.supabase.rpc("search_chat_documents", { p_account: ctx.accountId, p_document: dni });
    // 42501 = not allowed; the other two = the function is not there yet. Both mean "confirmed orders only", as before.
    if (chat.error && !["42501", "PGRST202", "42883"].includes(chat.error.code)) {
      console.error("[inbox] chat document lookup failed", { code: chat.error.code });
      return NextResponse.json({ error: "lookup_failed" }, { status: 500 });
    }
    const chatRows = chat.error ? null : ((chat.data ?? []) as { conversation_id: string }[]);
    if (access.kind !== "ok" && chatRows === null) return NextResponse.json({ error: "forbidden" }, { status: 403 });

    let found: { contact_id: string | null; conversation_id: string | null }[] = [];
    if (access.kind === "ok") {
      let query = ctx.supabase.from("order_confirmations")
        .select("contact_id, conversation_id")
        .eq("account_id", ctx.accountId)
        .eq("dni", dni)
        .order("confirmed_at", { ascending: false });
      query = (await visibleOrdersFilter(ctx.accountId, access.visibleFrom))(query);
      const { data, error } = await query.limit(51);
      if (error) {
        console.error("[inbox] confirmed DNI lookup failed", { code: error.code });
        return NextResponse.json({ error: "lookup_failed" }, { status: 500 });
      }
      found = data ?? [];
    }
    const rows = found.slice(0, 50);
    const chatIds = (chatRows ?? []).slice(0, 50).map((row) => row.conversation_id);
    return NextResponse.json({
      contact_ids: Array.from(new Set(rows.map((row) => row.contact_id).filter((id): id is string => typeof id === "string"))),
      conversation_ids: Array.from(new Set([...rows.map((row) => row.conversation_id).filter((id): id is string => typeof id === "string"), ...chatIds])),
      orders_found: rows.length,
      truncated: found.length > 50 || (chatRows?.length ?? 0) > 50,
      // Present only when the chat documents were searched.
      ...(chatRows === null ? {} : { chat_found: chatIds.length }),
    }, { headers: { "Cache-Control": "no-store, private" } });
  } catch (error) {
    return toErrorResponse(error);
  }
}
