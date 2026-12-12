# SHALOM-P05-B — Vía controlada para avisos logísticos a contactos solo BSUID (resumen técnico anonimizado)

Base: producción `be310dbe` (imagen `shalom-stage01-be310dbe24bb`). Este documento no contiene datos de clientes ni BSUID.

## Por qué no se envió todavía
El aviso de llegada lo envía el remitente de pedidos con `origin: 'automated'`; `recipient.ts` rechaza ese origen para un contacto solo BSUID (`bsuid_automated_blocked`) antes de llamar a Meta. Las únicas vías que hoy llegan a un BSUID son:
- `manual_reply`: exige una persona (actor) y su permiso; usarla sería suplantar a un agente.
- `flow`: exige una ejecución real de un Flow autorizado; usarla sería suplantar a Flows.
- Enviar directo a Meta dejaría el ledger (`order_shipment_messages`) sin reconciliar y sin idempotencia.
No existe una vía segura que conserve trazabilidad e idempotencia sin código nuevo, por lo que el envío se detuvo y se preparó este correctivo.

## Preflight (solo lectura, producción)
| Punto | Resultado |
|---|---|
| Graph API efectiva de mensajería | `v21.0` (constante en `meta-api.ts`; Calling usa `v27.0`, otra ruta). Sin cambio global. |
| Plantillas con `recipient` BSUID | Documentación de Meta: se permite `type: template` con `recipient` (no autenticación). Evidencia en producción: en 30 días, plantillas enviadas por agentes a contactos solo BSUID: `voucher_pedido_validado` y `resumen_pedido_confirmado` (≈84, delivered/read) y `pedido_llegada_destino` (3: 2 read, 1 delivered), todo sobre `v21.0`. |
| `pedido_llegada_destino` | APPROVED, `es`, categoría Utility. |
| Plantilla con saldo | `pedido_llegada_destino_saldo` APPROVED, pero `order_shipment_settings.arrival_balance_template_name` está sin configurar: el remitente usa siempre la plantilla base (igual que los 407 avisos enviados). Pendiente de decisión del propietario, no se cambió. |
| Webhooks de estado por BSUID | Los mensajes a BSUID de los agentes quedan con `status` delivered/read en `messages`: los webhooks se concilian por id de mensaje. |
| Salud | App sana, 0 reinicios, circuito normal, 0 vencidas. |
| Revalidación de los 8 | Los 8: En destino, seguimiento activo, sin cierre, BSUID activo, contacto no bloqueado, sin aviso equivalente ni mensaje de agente posterior, sin `wamid`. |

## Correctivo (este PR; no aplicado ni desplegado) — endurecido en P05-B.2
- Migración `20270126000000_bsuid_logistics_notice.sql` (aditiva; numerada después de la última aplicada en producción): `bsuid_logistics_settings` (interruptor por cuenta, apagado por defecto, lista de plantillas, tope por hora) y `bsuid_logistics_authorizations`, más tres funciones solo para `service_role`: `bsuid_logistics_authorize`, `bsuid_logistics_revoke_open` y `bsuid_logistics_send_check`.
- **Autorización vinculada**: al crearla (`bsuid_logistics_authorize`) captura tipo de mensaje, plantilla efectiva e idioma, pedido, conversación, contacto e identidad BSUID activa de la fila del ledger. Exige la confirmación de que una persona revisó la conversación (el control SQL de plantillas no ve el texto libre de agentes). Es de un solo uso, caduca (30 min por defecto) y se puede revocar.
- **Revalidación en cada envío** (`bsuid_logistics_send_check`), en una sola llamada: interruptor y plantilla permitida; claim_token y lease vigentes de la fila (un worker antiguo no puede consumirla; el lease se juzga con el reloj del remitente, como el resto del ledger); conversación, plantilla e idioma iguales a la fila; contacto de la conversación y no bloqueado; el BSUID que usará el transporte es, byte a byte, la identidad activa y la misma a la que se vinculó la autorización; envío solo con seguimiento **activo** En destino del mismo episodio (entregado, detenido/suspendido y requires_attention se rechazan), sin cierre administrativo ni cancelación; sin aviso equivalente por plantilla; **cualquier mensaje no-cliente escrito en la conversación después de crear la autorización la invalida**; y el tope por hora.
- **Atomicidad**: la comprobación toma un candado de transacción por cuenta (`pg_advisory_xact_lock`) y bloquea la fila del ledger (`FOR UPDATE`); el tope por hora se lee y se gasta dentro de ese candado, de modo que envíos concurrentes de pedidos distintos no lo superan, y dos workers sobre el mismo aviso no pasan ambos.
- Origen nuevo `logistics_notice`: el núcleo de envío lo rechaza si no es un mensaje de plantilla de su propia fila (misma plantilla, idioma y conversación); `customer-message.ts` es el único que lo construye. Las rutas HTTP (`/api/whatsapp/send`, `/api/v1/messages`) no lo aceptan ni lo construyen (prueba de código fuente). Los contactos con teléfono válido se resuelven antes de cualquier regla BSUID, exactamente como antes.
- `bsuid_send_blocked` pasa a `NO_AUTO_RETRY`: ya no gasta los 3 intentos y un fallo antes de Meta no se reintenta solo (necesita una autorización nueva).
- Pruebas: 29 de Vitest (`bsuid-logistics-notice.test.ts`); SQL en base limpia (`supabase/ci/bsuid-logistics-notice-test.sql`, paso de `migrations.yml`); suite de pila real con Meta simulado (`src/lib/orders/shalom/bsuid-logistics.qa.test.ts`: éxito y persistencia en la conversación original, sin autorización/caducada/revocada/consumida, interruptor apagado, identidad sustituida, aviso equivalente, texto libre posterior, contacto bloqueado, pedido entregado, claim/lease/plantilla/idioma/BSUID, aislamiento entre cuentas, dos workers, tope concurrente, error de Meta antes de aceptación, resultado incierto, fallo de persistencia tras aceptación, contactos tradicionales).
- Límite residual, documentado: entre la comprobación y la llamada HTTP a Meta no hay candado de identidad; si Meta reemplazara el BSUID en esa ventana de milisegundos, el envío usaría el valor ya verificado (Meta lo rechazaría o lo resolvería al mismo usuario) y la autorización queda consumida.

## Para recuperar los 8 (tras aprobar el despliegue; cada fase requiere autorización)
1. Aplicar la migración (aditiva, sin datos) y desplegar la imagen.
2. `enable`: interruptor `enabled=true` solo para InkaClick, tope 1/hora.
3. Para el primer aviso elegible: revisar la conversación, `authorize`, reencolar con `retry_shipment_message`, esperar el tick, verificar wamid, mensaje en la conversación original, ledger, autorización consumida y delivered/read. Solo tras el PASS, continuar con cada uno de los demás de la misma forma.
4. `finish`: apagar el interruptor y revocar autorizaciones no consumidas.

## Rollback (conserva evidencia)
Apagar `bsuid_logistics_settings.enabled`, revocar las autorizaciones abiertas (`bsuid_logistics_revoke_open`) y restaurar la imagen anterior. Las tablas, las autorizaciones consumidas y las filas de auditoría **se conservan**; eliminarlas es una decisión posterior y explícita, nunca la primera medida.

## P05-D: automatic authorization with a hard cap (opt-in, off by default)

Migration `20270127000000` (additive, depends on `20270126000000`): `bsuid_logistics_settings.auto_authorize` (default false) and a replaced `bsuid_logistics_send_check`.

When it is ON for an account and the send check finds no usable authorization, it creates one (`created_by = 'auto'`, 5 minutes) **only if nobody but the customer has written in the conversation since the notice was due** (no agent text, template or flow). Otherwise it answers `auto_not_eligible` and the notice stays `failed` for a person. Everything else is unchanged and still applies: binding to kind, template, language, conversation, contact and active BSUID, claim token and live lease, active tracking at En destino, no closure, cancellation, duplicate or equivalent notice, single use **per attempt**, and the per-account hourly cap `max_per_hour` (serialized by the advisory lock; `rate_limited` leaves the notice `failed` for a person). The audit row carries `mode: auto`.

Not covered by design: a notice given outside the CRM (a call, a personal chat) is invisible to the rule; turn the mode on only where that is acceptable.

Rollback (evidence kept): `UPDATE public.bsuid_logistics_settings SET auto_authorize = false, enabled = false; SELECT public.bsuid_logistics_revoke_open(<account>);` and, if needed, restore the previous image. No table or audit row is dropped.
