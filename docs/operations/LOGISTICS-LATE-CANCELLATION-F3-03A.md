# Cancelaciones tardías — Fase 3 · F3-03A (solicitud)

Base `70563aab` (#197). Migración `supabase/migrations/20261213000000_late_cancellation_requests.sql`.
**No aplicada en ningún sitio; apagada por defecto; sin ruta, pantalla ni cron. El SQL no se ha ejecutado hasta que `Migrations` lo pruebe.**

## 1. Flujo existente (leído en el código; no se consultó producción)

**Ejes independientes:** pedido (confirmado; `order_cancellations` lo marca anulado), logística (`pending_voucher → voucher_validated →
packing → ready_for_dispatch`), envío Shalom (`at_origin / in_transit / at_destination / delivered`; seguimiento `active /
requires_attention / stopped / delivered`), recojo (`waiting_pickup → alerted_15d → abandoned`), dinero (`unpaid / partially_paid / paid`).

**Anulación** (`cancel_order_confirmation`, botón «Anular» en Pedidos confirmados):

- Logística o Supervisor; Comercial, espectadores y sin área, no. Motivo obligatorio. Con pagos **confirmados**: solo Supervisor y
  reconocimiento explícito (`refund_required`).
- Es inmediata: **no hay solicitud, revisión ni aprobación**. No distingue si el pedido está despachado, en la agencia o en abandono.
- Se niega si el pedido está entregado o finalizado. Idempotente.
- Detiene el seguimiento y resuelve alertas. No borra pagos ni evidencias. No avisa a nadie (`customer_notice` queda `not_requested`).
- Después bloquea nuevos pagos, documentos, guías, plantillas y avances logísticos.

**Detener seguimiento** (`stop_order_shipment`, Supervisor) no anula el pedido. **No existe eliminación de pedidos** en la aplicación.
**No hay stock ni inventario** en el sistema. **Incidencia `AUD-12`** («Cancelación tardía», área Supervisor, prioridad alta) existe en el
catálogo; solo se crea a mano.

## 2. Reglas confirmadas y su fuente

| Regla | Fuente |
|---|---|
| F3-03A es **detección y solicitud**, sin bloqueo funcional; F3-03B (autorización y resolución) depende de D03 y D05 | documento «WACRM — Fase 3», roadmap |
| «D03 y D05 bloquean resolución definitiva; hasta entonces solo detección, solicitud y evaluación» | idem, F3-03 |
| La solicitud lleva motivo y solicitante, y evalúa voucher, embalaje, Shalom y pagos | idem, flujo de F3-03 |
| Situaciones: sin voucher ni embalaje → anulación existente; voucher; embalaje notificado; en tránsito; en destino; finalizado → posventa | idem, tabla de F3-03 |
| No borrar evidencia ni pagos ni falsear el seguimiento | idem |
| `AUD-12`: «Gestionar solicitud» | idem, catálogo; migración F3-01A |

El documento de Fase 3 **no está en el repositorio**: se tomó del material entregado al inicio de la fase.

## 3. Matriz propuesta

«Solicita» y «registra» en F3-03A: Logística o Supervisor. **Revisa y aprueba: pendiente (D05)** en todas las filas.

| Estado del pedido | Solicitud F3-03A | Evidencia registrada | Efecto en F3-03A | Pendiente F3-03B / Keyler |
|---|---|---|---|---|
| Confirmado sin voucher ni embalaje | no (`use_existing_cancellation`) | — | anulación existente | — |
| Voucher asociado / embalando | sí (`voucher`) | motivo, solicitante, estados | incidencia `AUD-12` | revisión física; adelanto |
| Embalaje notificado | sí (`packed`) | idem | idem | quién autoriza; flete |
| Guía registrada o en tránsito | sí (`in_transit`) | idem | idem; el envío no se toca | recuperar o entregar |
| En la agencia (incluye abandono) | sí (`at_destination`) | idem, con `pickup_state` | idem | retiro, retorno o reventa (D04) |
| Recogido, entregado o finalizado | no (`order_closed`) | — | posventa | definir posventa |
| Ya anulado | no (`order_cancelled`) | — | — | devolución si había pago |

**Permitido:** registrar, asignar y cerrar la incidencia con las funciones existentes. **No hace:** anular, aprobar, rechazar, detener el
envío, tocar pagos, documentos o logística, ni avisar.

## 4. Implementación

`request_late_cancellation(cuenta, actor, clave, pedido, motivo)`, solo `service_role`.

- Interruptores: `late_cancellation_settings.requests_enabled` (apagado) y los de incidencias.
- Lee el estado **después** de tomar los candados del envío y del pedido.
- Guarda en `late_cancellation_requests` (solo inserción): motivo, quién y con qué área, situación y hechos sin importes ni datos personales.
- Abre `AUD-12` con la función existente (reutiliza una abierta a mano).
- Misma clave: misma respuesta; clave reutilizada con otros datos: error; segunda solicitud con una abierta: `already_open`.

## 5. Dependencias de Keyler

| ID | Pregunta | Estado |
|---|---|---|
| D05 | ¿Comercial solicita, Logística verifica y Supervisor aprueba? Excepciones y límites | pendiente |
| D03 | Adelanto: devolver total o parcial, aplicar a otra compra o retener; quién registra y autoriza | pendiente |
| D04 | Recuperación física o reventa en destino; evidencia necesaria | pendiente |
| D13 | Quién asume flete, retorno y almacenaje | pendiente |

## 6. Riesgos

**Operativos (existentes, sin cambiar):**

1. Logística puede **anular al instante** un pedido ya despachado o en la agencia si no hay pagos confirmados; la solicitud no lo impide.
2. Quien tenga la incidencia puede cerrarla con texto libre: **cerrar no significa aprobar** ni anula nada.
3. Anular no cierra la incidencia `AUD-12` abierta.

**Financieros (existentes, por lectura de las funciones, la API y la pantalla de pagos; sin prueba en base de datos):**

4. `confirm_order_payment`, `void_order_payment` y `correct_order_payment` **no comprueban la anulación**; el candado solo impide pagos
   nuevos. Un pago registrado sin confirmar permite anular sin Supervisor y confirmarlo después, con `refund_required = false`.
5. `mark_order_delivered_manual` tampoco la comprueba: un pedido anulado sin seguimiento activo podría marcarse entregado.
6. La exportación a hojas e InkaClick no reciben la anulación (no se encontró referencia).

**De este incremento:** no tiene interfaz, así que nadie puede usarlo desde la aplicación; el candado del pedido hace esperar brevemente a
una anulación o edición simultánea.

## 7. Siguiente

Ruta y pantalla para registrar solicitudes; decidir D05 (también si Comercial registra); F3-03B. Los riesgos 4 y 5 merecen un cambio
aparte antes de resolver devoluciones.
