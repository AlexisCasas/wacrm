# Registro de un envío ya efectuado tras anular — Fase 3 · F3-05B.4 (R6e)

Base `981b6d3a` (#208). Migración `supabase/migrations/20261217000000_record_sent_after_cancellation.sql`.
**No aplicada en ningún sitio. El SQL no se ha ejecutado hasta que `Migrations` lo pruebe.** Ninguna prueba llama a Meta.

## 1. Diagnóstico exacto de R6e

Flujo (`src/lib/orders/logistics/packaging.ts`), cada paso es una transacción propia y **ninguna retiene un candado durante la red**:

1. `begin_template_dispatch` → despacho `claimed`.
2. Comprobaciones que aún pueden terminar en `failed` (conversación, evidencia, plantilla).
3. `mark_template_dispatch_sending` → `sending` **confirmado**. Desde aquí Meta puede recibir la plantilla.
4. `sendMessage` (llamada a Meta y mensaje guardado en la conversación): red, sin candados de base de datos.
5. `finish_template_dispatch(sent | failed | uncertain)` con `wamid` y `message_row_id`.

F3-05B.3 impide autorizar un envío **después** de anular (paso 3) y reintentarlo. Pero la anulación puede confirmarse entre 3 y 5, y no puede evitarse: sería necesario retener un candado
durante una llamada de red. Entonces `finish(sent)` completaba el empaquetado con un `UPDATE` de `order_logistics`, que la guarda de anulación rechaza (`23514`). La excepción deshacía **todo**
el `finish`: el despacho quedaba `sending` aunque el mensaje salió y se guardó en el chat, la aplicación respondía 500 `dispatch_record_failed`, a los 5 minutos el despacho pasaba a `uncertain`
y `resolve_template_dispatch(confirmed_sent)` fallaba por la misma razón. Resultado: WACRM no conservaba el resultado real del envío.
`failed` y `uncertain` nunca tuvieron el problema (no tocan `order_logistics`).

## 2. Validación de la alternativa A frente a las condiciones

| Condición | Cómo se cumple |
|---|---|
| No iniciar ni reintentar envíos tras anular | No se toca `begin`/`mark` (F3-05B.3): siguen respondiendo `order_cancelled`. Un despacho `uncertain` o `failed` de un pedido anulado no se reintenta (`begin` → `uncertain` / `order_cancelled`). |
| No marcar `sent` sin evidencia válida | Se conserva la exigencia de `wamid` (`wamid_required`) y que `sent` solo salga de `sending` y `confirmed_sent` solo de `uncertain`. El caso de «resolución humana» conserva su semántica. |
| No reactivar el pedido | La anulación no se toca; la fila de `order_logistics` **no se modifica** (el estado queda como estaba). |
| No modificar pagos | La función no escribe en pagos. |
| No mover conversaciones a Comercial | No se llama a ninguna función de finalización ni de conversación. |
| No reactivar el seguimiento de Shalom | No se toca `order_shipments`. |
| Conservar wamid, identificadores y auditoría | Se escribe el despacho `sent` con `wamid` y `message_row_id` y el historial `template_sent`, exactamente como antes. |
| No reintentar resultados inciertos | Sin cambios: `uncertain` bloquea `begin`; solo una persona lo resuelve. |
| Sin duplicaciones ante respuestas repetidas | La misma salida otra vez responde `changed: false` **antes** de cualquier otra cosa; otro `wamid` no sobrescribe el primero (y un `wamid` pertenece a un solo despacho, índice único). |
| Permisos y aislamiento | Sin cambios (`order_logistics_actor`, cuenta del despacho). |
| La anulación ocurre durante la red sin candados | Cierto: `mark` ya confirmó `sending` y la red no tiene transacción abierta; el `finish` es una transacción nueva. Las carreras la reproducen con `mark` confirmado, la anulación en medio y el `finish` después. |

La alternativa A cumple todas las condiciones. No se detectó ningún bloqueo.

## 3. Solución

Una migración aditiva reemplaza **dos funciones**, cada una idéntica a su migración original salvo líneas marcadas `F3-05B.4 BEGIN / END` (un test estático lo comprueba):

- **Candado:** `order_payments_lock(pedido)`, el mismo que toma `cancel_order_confirmation` antes de escribir, **antes** del candado de logística (orden payments → logistics, como F3-05B.3). La
  anulación se lee después. Finish/resolve y la anulación quedan serializados: si el `finish` confirma primero, completa el empaquetado y la anulación llega después (comportamiento de siempre);
  si la anulación confirma primero, el `finish` que esperó la ve.
- **Pedido anulado:** el envío se registra igual que antes (despacho `sent`, `wamid`, `message_row_id`, historial) y **se omite** `order_logistics_complete_packaging`. Respuesta:
  `{"ok": true, "changed": true, "status": "sent", "order_status": <estado de logística sin cambios>, "order_cancelled": true}`.
- **Aplicación:** si la respuesta trae `order_cancelled`, `packaging.ts` responde 200 `sent` con `order_status: packing` y `order_cancelled: true` (un hecho, no un fallo ni un reintento);
  `resolveDispatch` propaga la marca. Meta se llama una sola vez.

Distinción **confirmado / incierto:** respuesta confirmada por Meta (`wamid`) → `sent`; error de red o mensaje no guardado → `uncertain` (no se reintenta); rechazo definitivo de Meta → `failed`;
confirmación de una persona → `confirmed_sent` / `confirmed_not_sent`.

## 4. Pruebas (en el PostgreSQL desechable de GitHub Actions)

- `supabase/ci/record-sent-after-cancel-test.sql`: A y H (pedido no anulado, flujo sin cambios), B y D (anulación entre `sending` y `finish`, respuesta tardía con `wamid`), C (entre `uncertain` y
  `resolve`), E (respuesta repetida, otro `wamid` no sobrescribe), F (incierto tras anular: no se reintenta), G (error definitivo), J (roles, cuentas, permisos), K (pagos, evidencias y el resto del pedido
  intactos; huella antes y después), L (la logística no avanza); sin `wamid` no hay `sent`; solo desde `sending` / `uncertain`.
- `supabase/ci/record-sent-after-cancel-concurrency.sh`: cuatro carreras con solapamiento real (registro y anulación, anulación y registro, anulación y confirmación, dos registros simultáneos).
- `src/lib/orders/logistics/record-sent-after-cancel-contract.test.ts` (estático) y los tests de `packaging` con el remitente de Meta simulado (Meta se llama una vez, nada se reintenta).
- `Migrations` reaplica la migración dos veces. **I** (dos finalizaciones simultáneas) está en la última carrera.

## 5. Riesgos residuales

- **Entre `sendMessage` y `finish`**, si la aplicación muere o `finish` falla dos veces, el despacho queda `sending` y pasa a `uncertain` (solo lo resuelve una persona): sin cambios, no es R6e.
- El mensaje de una plantilla enviado a un cliente cuyo pedido se anuló **ya salió** y no puede deshacerse; esta corrección solo garantiza que WACRM lo registre. Si ese aviso al cliente es aceptable es una
  decisión operativa (alternativa B del documento de F3-05B.3: que la anulación rechace con un despacho en vuelo), que no se implementa aquí.
- R1 y R4 siguen sin tocar (D03, D04, D05, D13 de Keyler). `associate_order_document` no se revisó. La migración no está aplicada y la pila de Fase 3 debe rehacerse sobre #188.
