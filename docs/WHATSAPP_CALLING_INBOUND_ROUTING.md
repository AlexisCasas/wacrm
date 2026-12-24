# CALL-ROUTE-01 — Incoming calls by active order

## Rule

Decided once, when an incoming call starts, and stored on `whatsapp_call_sessions`.

| Chat of the caller | `inbound_route` | `inbound_route_reason` | Rings |
|---|---|---|---|
| At least one active order | `logistics` | `active_order` | Logistics, Supervisor |
| No orders, or all finished | `commercial` | `no_active_order` | Commercial, Supervisor |
| Caller matches no single contact | NULL | `contact_unresolved` | Logistics, Supervisor (previous behaviour) |
| Order lookup failed | NULL | `order_lookup_failed` | Logistics, Supervisor (previous behaviour) |
| Call that predates this change, or outgoing | NULL | NULL | Unchanged |

**Active order:** not administratively closed, not cancelled, not excluded from the confirmed-orders list, not delivered by the carrier, and without a manual delivery (`contact_has_active_order`, the same predicate as `resume_contact_after_admin_close`).

Commercial can only claim, answer, reject and hang up calls routed to it. Outgoing calls, call-permission requests and Logistics calls stay as before. Nobody's conversation or order assignment changes.

There is no availability or queue concept: a call nobody answers expires, and it is never passed to the other profile. If an account has no Commercial member, only Supervisor can answer its Commercial calls.

## Audit

```sql
SELECT inbound_route, inbound_route_reason, count(*)
  FROM public.whatsapp_call_sessions
 WHERE direction = 'USER_INITIATED' AND inbound_routed_at IS NOT NULL
 GROUP BY 1, 2 ORDER BY 1, 2;
```

## Release order

1. Apply `20270225000000_whatsapp_call_inbound_routing.sql` as `supabase_admin` (owner of the calls table; the current application ignores it). It changes `conversations_select`: time the inbox list before and after.
2. Deploy the application. It reads the new columns, so it must not go first.

Rollback: application first, then `supabase/rollback/20270225000000_whatsapp_call_inbound_routing_rollback.sql`.

## Tests

- `supabase/ci/whatsapp-call-routing-test.sql` (Migrations workflow)
- `src/app/api/whatsapp/calls/route.inbound-routing.test.ts`

## Acceso temporal al chat (solo lectura)

El destino sigue a los pedidos, pero la visibilidad del chat sigue a `conversation_routing.stage`; pueden no coincidir. Mientras la llamada entrante sigue viva, el perfil destinatario puede **leer** ese chat (conversación, mensajes y reacciones).

- Función `live_call_conversation_ids()`, políticas nuevas `*_select_live_call` en mensajes y reacciones, y la comprobación dentro de `conversations_select` (acepta la definición del repositorio y la de producción, CPU-02). Como política aparte, la lista de conversaciones pasaba de 3 ms a 1,7 s.
- No permite escribir, editar, borrar, reasignar, enviar, iniciar flujos, pedir borradores de IA, pausar la IA ni cambiar etiquetas de Logística.
- Se cierra al terminar o rechazarse la llamada. Si el aviso de fin se pierde: 5 minutos sin contestar, 4 horas conectada.
- El chat ya abierto puede seguir en la lista del navegador hasta recargar; la base deja de entregar datos.

Límites sin comprobar: el coste de la versión corregida no se ha medido con datos reales; el CI comprueba que la lista sigue usando el índice de la cuenta.

