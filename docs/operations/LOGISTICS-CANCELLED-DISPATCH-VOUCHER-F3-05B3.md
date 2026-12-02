# Pedido anulado: envío de plantilla y revisión del voucher — Fase 3 · F3-05B.3 (R6a–R6d y evaluación de R6e)

Base `f127bb29` (#207). Migración `supabase/migrations/20261216000000_cancelled_order_dispatch_voucher_guards.sql`.
**No aplicada en ningún sitio. El SQL no se ha ejecutado hasta que `Migrations` lo pruebe. R6e NO está implementado.**

## 1. Causa (reproducida en PostgreSQL desechable por F3-05B.2)

Las guardas de anulación solo cubren `INSERT` (pagos, documentos, envíos, despachos de plantilla) y los cambios de estado de `order_logistics`. Cuatro operaciones son
`UPDATE` de un despacho o de un documento y nunca comprobaron la anulación:

| ID | Operación | Qué ocurría después de anular |
|---|---|---|
| R6a | `mark_template_dispatch_sending` | `claimed → sending`: la autorización para llamar a Meta |
| R6b | `begin_template_dispatch` (reintento) | un despacho `failed` con la misma clave pasaba a `claimed`, intento + 1 |
| R6c | `review_order_document` · `validate` | un voucher nuevo reemplazaba (`superseded`) al validado |
| R6d | `review_order_document` · `correct` / `reject` | cambiaban los datos o el estado de un voucher pendiente |

## 2. Solución (R6a–R6d)

Tres funciones reemplazadas, **cada una idéntica a su migración original salvo líneas marcadas** `F3-05B.3 BEGIN / END` (un test estático lo comprueba línea a línea):

- **Candado:** `order_payments_lock(pedido)`, el mismo que `cancel_order_confirmation` toma antes de escribir la anulación. La comprobación se lee **después**, así que
  anulación y operación quedan serializadas: la que confirme primero decide y la que esperó ve a la otra.
  Orden de candados payments → logistics (la anulación nunca toma el candado de logística y ninguna función toma logística y luego payments): no se crea ningún ciclo.
- **Respuesta:** `{"ok": false, "reason": "order_cancelled"}` (la razón que ya usan las rutas de pagos; HTTP 409). Un rechazo **no escribe nada**.
- `begin_template_dispatch`: dos rechazos, el reintento de un despacho fallido (R6b) y el primer intento (que antes fallaba con la excepción `23514`; ahora responde con la razón).
- `mark_template_dispatch_sending`: rechaza si la anulación existe (R6a). El despacho queda `claimed`; la aplicación lo cierra como `failed` (ver sección 4).
- `review_order_document`: rechaza `validate`, `correct` y `reject` (R6c, R6d) **después** de las respuestas idempotentes y de `frozen`, y antes de las demás comprobaciones.
- **No cambia:** las repeticiones (despacho ya `sent`, voucher ya validado o rechazado), las razones `frozen`, `not_packing`, etc., los permisos, `finish_template_dispatch`,
  `resolve_template_dispatch`, pagos, anulación y aprobación. No se borra ningún voucher ni historial.
- **Cambio de precedencia (documentado):** en un pedido anulado, `validate` sin datos revisados o con la logística ya en `packing` ahora responde `order_cancelled` en vez de
  `reviewed_data_required` / `order_locked`. Sigue siendo un rechazo.

## 3. Contrato de la aplicación

- `src/lib/orders/logistics/packaging.ts`: `order_cancelled` → 409 en el contrato de `begin`; si `mark_template_dispatch_sending` responde `order_cancelled`, **no se llama a Meta**
  y el despacho se cierra con `finish(failed, order_cancelled)` (un hecho, no un reintento). Las demás negativas de `mark` siguen respondiendo `in_progress`.
- `src/lib/orders/logistics/review.ts`: `order_cancelled` → 409.
- Pruebas con el remitente de Meta simulado (`packaging.test.ts`): ninguna llamada a Meta; el despacho se cierra como `failed`.

## 4. R6e — evaluación técnica (NO implementado)

**R6e:** si la anulación llega después de que `mark_template_dispatch_sending` confirmó `sending`, la plantilla puede haberse enviado ya; luego `finish_template_dispatch(sent)` falla
con `order_cancelled` (la finalización del empaquetado actualiza `order_logistics`, que está protegida). La excepción deshace **todo** el `finish`: el despacho queda `sending`, aunque
el mensaje salió y la aplicación ya lo guardó; tras 5 minutos `begin` lo marcaría `uncertain`. `resolve_template_dispatch(confirmed_sent)` falla igual por el mismo motivo.

**Punto exacto a partir del cual Meta pudo ser llamada:** el *commit* de `sending` en `mark_template_dispatch_sending` (`packaging.ts`: mark → `sendMessage` → finish). Antes de ese commit
nunca se llamó a Meta (las fallas anteriores se registran como `failed`, definitivas). R6a elimina el caso «autorizar después de anular», pero **la ventana entre ese commit y `finish` permanece**:
una anulación que llega en ella no puede evitarse (no se puede retener un candado durante una llamada de red).

**Qué debe poder registrarse tras la anulación:** `failed` y `uncertain` ya funcionan (solo actualizan el despacho y el historial). Lo que falla es `sent` / `confirmed_sent`.

### Alternativas

| | Descripción | Duplicación | Riesgo / coste |
|---|---|---|---|
| **A (recomendada)** | En `finish(sent)` y en `resolve(confirmed_sent)`, si el pedido está anulado: guardar el hecho (`sent`, `wamid`, `message_row_id`, historial) y **omitir** `order_logistics_complete_packaging`. Respuesta `order_status: packing`, `order_cancelled: true`. | Ninguna: no autoriza envíos nuevos. | Cambia `finish`/`resolve` (cierre de un envío real): exige pruebas con carreras y con el remitente simulado. |
| B | `cancel_order_confirmation` rechaza (`dispatch_in_flight`) mientras exista un despacho `claimed`/`sending`/`uncertain`. | Ninguna. | Cambia el contrato de la anulación; puede bloquearla hasta 5 minutos o hasta que una persona resuelva un `uncertain`: decisión operativa. |
| C | Tabla aparte de «envíos posteriores a la anulación» sin tocar `order_template_dispatches`. | Ninguna. | Más piezas y un segundo lugar donde mirar. |

**Garantías que cualquier alternativa debe conservar:** el pedido anulado **no se reactiva** (la anulación es inmutable y la logística no avanza); el seguimiento sigue cancelado; los identificadores
externos (`wamid`, `message_row_id`) y la evidencia se conservan; un envío `uncertain` sigue sin reintentarse (ya lo impiden `begin` → `uncertain` y R6b); no se envían mensajes reales en pruebas.

**Estado:** no se modificó `finish_template_dispatch` ni `resolve_template_dispatch`. R6e **no se declara PASS**. Antes de implementarlo hacen falta: la elección entre A, B y C, y las pruebas de
carrera (anulación durante `sending`, `finish` después, `resolve`) con el remitente simulado. Las carreras 2 y 6 del script de concurrencia registran la ventana tal como es.

## 5. Pruebas (en el PostgreSQL desechable de GitHub Actions)

- `supabase/ci/cancelled-dispatch-voucher-test.sql`: flujos de pedidos no anulados conservados (begin, replay, mark, finish sent, reintento de un `failed`); R6a, R6b, R6c y R6d; anulación antes
  de `begin`, entre `begin` y `mark`, y reintento tras anular; voucher ya validado y voucher pendiente; replays y `frozen` sin cambios; otras precondiciones con su razón; roles, cuentas y permisos;
  cada rechazo cambia **cero** filas de negocio (huella); R3 sigue corregido; R1 solo se observa.
- `supabase/ci/cancelled-dispatch-voucher-concurrency.sh`: siete carreras con solapamiento real (anulación contra `mark`, `mark` contra anulación, `begin`, reintento, validación, validación contra
  anulación y dos `begin` simultáneos).
- `src/lib/orders/logistics/cancelled-guards-contract.test.ts` (estático) y los tests de `packaging` y `review` con el remitente de Meta simulado.
- `Migrations` reaplica la migración dos veces. Ninguna prueba llama a Meta.

## 6. Riesgos residuales

R6e (ventana entre `sending` y `finish`); R1 (confirmar un pago tras anular) y R4 (anulación en agencia) siguen sin tocar; `associate_order_document` (asociar un voucher suelto a un pedido
anulado) no se revisó; la migración sigue sin aplicarse y la pila de Fase 3 debe rehacerse sobre #188.
