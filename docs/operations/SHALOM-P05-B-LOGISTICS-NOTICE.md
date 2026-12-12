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

## Correctivo (este PR; no aplicado ni desplegado)
- Migración `20270122000000_bsuid_logistics_notice.sql` (aditiva): `bsuid_logistics_settings` (interruptor por cuenta, apagado por defecto, lista de plantillas, tope por hora), `bsuid_logistics_authorizations` (una autorización de un solo uso por fila del ledger, con caducidad) y `bsuid_logistics_send_check` (solo `service_role`).
- Origen nuevo `logistics_notice` en `recipient.ts`/`send-message.ts`; `customer-message.ts` lo usa con su fila del ledger. El resto de orígenes (`automated`, `flow`, `manual_reply`, IA, API pública) sigue bloqueado.
- La función revalida en cada envío: interruptor, plantilla permitida y coincidente con el ledger, fila en `sending`, conversación y contacto coherentes, contacto no bloqueado, BSUID activo, pedido En destino del mismo episodio con seguimiento activo, sin cierre administrativo, sin duplicado (ledger único por pedido/episodio/tipo), sin aviso equivalente en la conversación, sin `wamid`, tope por hora y autorización vigente. Consume la autorización de forma atómica y audita.
- `bsuid_send_blocked` pasa a `NO_AUTO_RETRY`: ya no gasta los 3 intentos.
- Pruebas: 19 de Vitest (`bsuid-logistics-notice.test.ts`) y SQL en base limpia (`supabase/ci/bsuid-logistics-notice-test.sql`, paso nuevo de `migrations.yml`).

## Para recuperar los 8 (tras aprobar y desplegar este PR; requiere autorización adicional por la migración)
1. Aplicar la migración (aditiva, sin datos).
2. Insertar el interruptor `enabled=true` y una autorización por cada una de las 8 filas del ledger.
3. Reencolar con `retry_shipment_message` de uno en uno (piloto primero), verificar wamid, mensaje en la conversación, ledger y webhook delivered/read antes de continuar.
4. Apagar el interruptor al terminar.

## Rollback
`DROP FUNCTION bsuid_logistics_send_check; DROP TABLE bsuid_logistics_authorizations, bsuid_logistics_settings;` y redesplegar la imagen anterior. Nada más depende de ellos.
