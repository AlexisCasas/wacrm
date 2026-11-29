# Estado logístico + Cobranza: filtros en Pedidos confirmados e Inbox

Estado: **implementado, NO desplegado, migración NO aplicada** (propuesta: `supabase/migrations/20261206000002_order_state_filters.sql`).
Base: producción `2242fc4d60a66bc7eba2fa95f6df9e24db7fbb39` (rama `feat/logistics-financial-inbox-filters-20261128`).

## Qué hace

* **Pedidos confirmados:** nuevo filtro independiente **Estado** (Todos, Confirmado, Procesados, En tránsito, En destino, No encontrado en Shalom,
  Finalizado) junto al filtro de Cobranza (Todos, Con saldo, Sin pagar, Pago parcial, Pagado) y al de "estado de integración" que ya existía
  (InkaClick; no se tocó). Se combinan entre sí, con la búsqueda y con "En abandono".
* **Inbox (solo usuarios de Logística/Supervisor):** dos filtros, Estado y Cobranza, al costado de Etiquetas; y, bajo el último mensaje de cada chat
  con pedido confirmado, un chip de Estado y uno de Cobranza (junto a las tags del contacto, que no se reemplazan).

## Mapping de Estado (única fuente: `public.order_ui_status()`)

Precedencia, gana la primera que coincide:

| # | Estado | Condición |
|---|--------|-----------|
| 1 | Finalizado | `order_shipments.logistic_status = 'delivered'` o `tracking_state = 'delivered'` |
| 2 | No encontrado en Shalom | `tracking_state = 'requires_attention'` **y** `last_error_kind = 'order'` **y** `last_error_code in ('not_found','order_not_available')` |
| 3 | En destino | `logistic_status = 'at_destination'` |
| 4 | En tránsito | `logistic_status = 'in_transit'` |
| 5 | Procesados | `logistic_status = 'at_origin'` **o** `order_logistics.status in (voucher_validated, packing, ready_for_dispatch)` |
| 6 | Confirmado | todo lo demás (sin envío, sin fila de logística, o `pending_voucher`) |

Nunca se muestran los estados de entrega a InkaClick (held, pending, sending, sent, acknowledged, failed, dead). Un `requires_attention` por otro
motivo (credenciales, guía inválida…) **no** es "No encontrado": cae al estado logístico que le corresponda.
`src/lib/orders/order-state.ts` repite la misma precedencia en TypeScript (tipos, listas, colores y `deriveOrderUiStatus`); un test comprueba que la
función SQL conserva las mismas ramas en el mismo orden.

## Cobranza

Se lee de `order_financials.financial_status`, con la semántica que ya tenía Pedidos confirmados: **Con saldo** = `unpaid` o `partially_paid`,
**Sin pagar** = `unpaid`, **Pago parcial** = `partially_paid`, **Pagado** = `paid`. Un pedido sin fila financiera (frecuente en pedidos sin seguimiento de pagos) no tiene chip
de Cobranza y no coincide con ningún filtro de Cobranza distinto de "Todos": no se inventa saldo.

## Regla multi-pedido (auditada con datos reales, solo lectura)

Auditoría de solo lectura: la gran mayoría de las conversaciones tiene un único pedido y existe una minoría con varios. Al auditar, esos pedidos no
presentaban diferencias de logística, envío ni pago entre sí, así que la regla no cambiaba ningún chip en ese momento; se fija para cuando avancen.
Una conversación se representa con **un** pedido:

1. los pedidos que **no** están Finalizados van antes que los Finalizados (el pedido abierto es el que Logística tiene que atender);
2. el de `confirmed_at` más reciente;
3. desempate por `id` mayor (determinista).

El chip y el filtro usan **el mismo pedido**: un chat con un pedido en tránsito y otro finalizado se ve "En tránsito" y aparece en ese filtro, y no
en "Finalizado". Estado y Cobranza del chip salen del mismo pedido, nunca mezclados.

**Relación pedido ↔ conversación:** por el contacto (`conversations` es única por `(account_id, contact_id)`). `order_confirmations.conversation_id` solo
se usa para pedidos sin contacto (casos excepcionales) porque puede quedar desactualizado.

## Arquitectura

Nada se guarda: cuatro funciones SQL `STABLE`, **`SECURITY INVOKER`** (corren con la sesión del usuario, RLS de cada tabla aplica; no hay service
role ni `SECURITY DEFINER`), todas con `revoke ... from public, anon` y `grant execute ... to authenticated, service_role`.

| Función | Uso |
|---|---|
| `order_ui_status(...)` | mapping puro (`IMMUTABLE`) |
| `confirmed_orders_by_ui_status(account, estado, cobranza)` | Pedidos: filas de `order_confirmations` en ese estado (y cobranza); la ruta le agrega búsqueda, cursor keyset, orden y límite |
| `inbox_conversation_order_states(account, ids[])` | una fila por conversación: `ui_status` + `financial_status` del pedido representativo. `ids` limita el trabajo a los chats en pantalla |
| `inbox_conversations_by_order_state(account, estado, cobranza)` | filas de `conversations` cuyo pedido representativo cumple; el Inbox le agrega embed de contacto, orden, paginación y todas las ramas de búsqueda |

Seguridad: todas exigen `order_logistics_access(account)` (flag ON + operational_role logistics/supervisor + agent+). Comercial, viewer, sin área o
flag OFF reciben **vacío** (no un "Confirmado" falso construido con filas que RLS les oculta). Solo participan conversaciones que el usuario puede ver
(RLS de `conversations`), así que un chip no puede colgarse de un chat que no puede abrir. Las funciones devuelven ids y dos estados: ni teléfono ni DNI.

**Pedidos:** `GET /api/orders/confirmed?state=…&financial=…`. Con `state` la fuente es la función; Cobranza viaja como argumento porque PostgREST
(v14.12) rechaza un filtro sobre un recurso embebido cuando la fuente es una llamada a función. Sin `state` la consulta es exactamente la de antes.

**Inbox:** con un filtro activo, `baseQuery()` pasa a `supabase.rpc('inbox_conversations_by_order_state', …).select(INBOX_CONVERSATION_SELECT)`; el
embed, `contact.blocked`, el orden, la paginación y las ramas de búsqueda (teléfono exacto, pedidos por BSUID, texto libre, mensajes) se aplican igual
encima. Sin término de búsqueda el conjunto se lee **completo** paginado de 1000 en 1000 (como ya hacía la búsqueda), porque un filtro puede coincidir
más allá de la primera página. Tags, compañía, no leídos, abiertas/cerradas siguen siendo filtros del lado cliente sobre ese conjunto. Un chat que
llega por realtime y no estaba en el conjunto del servidor solo se muestra si su propio chip cumple el filtro.

**Chips:** una llamada por lote (500 ids) con los chats cargados; los chats nuevos se piden de forma incremental; sin polling. Si falla, el Inbox
sigue igual y simplemente no muestra chips.

**Refresco:** `LOGISTICS_CHANGED_EVENT`, `SHIPMENT_CHANGED_EVENT` y `PAYMENTS_CHANGED_EVENT` vuelven a leer los chips en un lote; si hay un filtro
activo recargan también la lista. En Pedidos recargan solo si hay Estado activo (pagos: solo con Cobranza activa, como antes).

## Rendimiento

Medición sobre una base sintética temporal (volumen del orden de una cuenta grande, esquema real con RLS activa, usuario autenticado de Logística),
con `EXPLAIN (ANALYZE)`; la carga base del Inbox se mide con el mismo método como referencia. Son tiempos sintéticos, no mediciones de producción.

| Consulta | ms |
|---|---|
| Inbox sin filtros (consulta actual, primera página) | 1 955 |
| Chips de 1000 chats cargados (1 lote) | 179 |
| Inbox + Estado | 193 |
| Inbox + Cobranza | 190 |
| Inbox + Estado + Cobranza | 205 |
| Inbox + Confirmado (conjunto más grande) | 201 |
| Pedidos + Estado (página de 51, con Cobranza) | 83 |
| Pedidos + Confirmado (conjunto más grande) | 82 |

Lección de la medición: unir `order_confirmations` con `conversations` en un join normal hacía que el planner hasheara toda la tabla de conversaciones y
evaluara la política de RLS en cada una (~1 s). Se resolvió con `LATERAL … OFFSET 0` (un lookup por índice `(account_id, contact_id)` por pedido);
`LIMIT 1` empeoraba el plan (>5 min). Esa decisión está comentada en la migración y cubierta por un test.
**Índices: no hace falta ninguno** (se reutilizan `idx_conversations_account_contact`, `order_confirmations_contact_idx` y las PK de logística,
envíos y finanzas). El costo extra de cada carga del Inbox es una llamada de acceso (booleano) más una llamada de chips en segundo plano.

Se verificaron además, con un PostgREST v14.12 efímero contra esa base (ya eliminado), las formas exactas de petición que envía la app (`rpc` + embed
`contact:contacts!inner`, `contact.blocked`, `or` sobre el contacto, `ilike` de mensajes, `in(contact_id)`, `limit/offset`, cursor keyset).

## Tests

* Mapping y precedencia, regla multi-pedido, paridad con el SQL: `src/lib/orders/order-state.test.ts`
* Migración (sin DEFINER, gates, grants, sin DDL de datos): `src/lib/orders/migration-order-state-filters.test.ts`
* Lookup del Inbox (lotes, chips, filtros, acceso): `src/lib/inbox/order-state-lookup.test.ts`
* Componente del Inbox (acceso, chips, filtros server-side, combinaciones, eventos): `src/components/inbox/conversation-list.order-state.test.tsx`
* Ruta de Pedidos (cada estado, Estado+Cobranza, búsqueda, cursor, 400 inválidos, cuenta de la sesión): `src/app/api/orders/confirmed/route.test.ts`
* Workspace de Pedidos (cada estado, combinaciones, load more, limpiar, eventos): `src/components/orders/confirmed-orders-workspace.test.tsx`
* El mock de `conversation-list.search.test.tsx` aprendió a responder `order_logistics_access` (sin él contaba esa llamada como una búsqueda de pedidos).

## Despliegue y rollback (para cuando se autorice)

1. Aplicar `20261206000002_order_state_filters.sql` (solo `create or replace function` + grants; transacción única, sin tablas, columnas ni datos;
   sin bloqueos relevantes). Requiere que `order_logistics_access` exista (ya está).
2. Desplegar la imagen de esta rama con el procedimiento blue/green habitual. El código viejo ignora las funciones nuevas.
3. **Rollback de app:** volver a la imagen anterior (`wacrm-app:customer-templates-2242fc4d`); sin migración inversa obligatoria.
4. **Rollback de la migración (opcional):** `drop function public.inbox_conversations_by_order_state(uuid,text,text), public.inbox_conversation_order_states(uuid,uuid[]), public.confirmed_orders_by_ui_status(uuid,text,text), public.order_ui_status(text,text,text,text,text);`
   Si la app nueva corre sin las funciones: el Inbox muestra las listas normales sin filtros ni chips (la llamada de acceso devuelve error/false) y
   Pedidos devuelve error solo al pedir un Estado.

## Pendiente / decisiones para el dueño del producto

* El filtro existente "estado de integración" de Pedidos (held / pending / …) sigue visible tal cual; el pedido dice que esos estados no se muestren
  en el nuevo mapping, pero no pide quitar ese filtro. Se dejó intacto y rotulado distinto ("Estado: …" frente a "Todos los estados"). Si se quiere
  retirar o renombrar, es un cambio de interfaz independiente.
* Un usuario Comercial no ve filtros ni chips (los datos de Logística no se le abren). Si se quiere mostrar solo Cobranza a Comercial en sus propios
  chats, requiere una función aparte con `order_payments_summary_access`.
