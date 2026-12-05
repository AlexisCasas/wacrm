# Fase 3 — Propuesta de decisiones de negocio D03–D17 (para aprobación)

**Estado: PROPUESTA / NO APROBADA.** El dueño del producto pidió resolver D03 y las decisiones pendientes. Este documento es para revisión comercial, legal y de operaciones, **no es una instrucción para implementar reglas irreversibles ni autoriza un despliegue**. Referencia: `WACRM_Fase_3_Propuesta_Funcional(2).pdf` (30/11/2026, v0.2, pp. 6–12). Mantener D01/D02/D06/D07 ya aprobadas conforme al documento; no reinterpretarlas.

> **Actualización funcional confirmada (05/12/2026):** el dueño del producto aprobó D-NR-01..04 (20/30 días desde llegada a destino, Cobranza gestiona/Logística confirma retorno/Supervisor excepciones, cancelación normal con devolución registrada vs no recogido con evaluación de costos, salida de activos solo al marcar Atendido/Solucionado). Véanse [planning funcional](F3-NON-PICKUP-FUNCTIONAL-PLAN-20261205.md) y [planning técnico](F3-NON-PICKUP-TECHNICAL-PLAN-20261205.md). **Esto no aprueba retenciones, cargos, reventa ni despliegue.** Excluir modificación de plantilla/fotografía de embalaje. Las propuestas D03–D17 conservan pendientes las decisiones no cubiertas por esas cuatro aprobaciones.

**Aclaración de acceso operativo (05/12/2026):** el filtro de no recogidos/ofertas y la coordinación de derivaciones son compartidos por usuarios autorizados de Logística dentro de una misma cuenta; no son exclusivos de Cobranza. Esto no amplía permisos de devolución, retención, reventa o constatación física.

**Aclaración D03:** la devolución registrada para **cancelaciones normales** está confirmada. Para **no recogidos** se aprobó la revisión de gastos por Cobranza según política aplicable, pero no un importe, causal o aprobación automática de retención. Las propuestas de este documento siguen siendo propuestas para cancelaciones tardías y reventa.

## Propuesta prioritaria

| ID | Decisión recomendada (pendiente de confirmar) | Evidencia / guardas de aceptación |
|---|---|---|
| **D03** | **Adelanto original no se retiene automáticamente ni se traslada a una nueva venta.** Ante cancelación tardía se abre revisión financiera: importe cobrado y confirmado, costo documentado y condiciones aceptadas; **por defecto proponer devolución íntegra de lo recibido**, salvo que una retención/gasto proceda conforme a la relación contractual y normativa aplicable y se autorice expresamente. Supervisor autoriza la resolución; ejecución y registro de devolución por la persona responsable de finanzas, con comprobante y confirmación humana. Si el pago está `recorded` o en disputa, estado `pending_reconciliation` sin ejecutar devolución/retención. | Solicitud, estado de pago, motivo, política/consentimiento aplicable, aprobador distinto de ejecutor, monto y comprobante; ledger idempotente; prohibido borrar pagos originales o reembolsar automáticamente. No asumir asesoría legal. |
| **D04** | **Recuperación y reventa solo después de retorno a almacén, inspección y liberación del producto**; nunca disponer del bien automáticamente por D+16. Reventa en agencia de destino **desactivada** hasta acuerdo explícito y confirmación verificable de Shalom y del derecho a disponer del bien. | Evidencia de recuperación física, fotos/estado, control por unidad, almacenista verificador, referencia al pedido original; si cliente original recoge o hay tracking dudoso, bloqueo hasta aclaración. |
| **D05** | **Segregación de funciones:** Comercial crea solicitud y registra comunicación; Logística valida estado de guía, mercancía y evidencia; **Supervisor aprueba/rechaza** cancelación tardía, recuperación, reserva y reventa. Operador que solicita o verifica no puede autoaprobar la misma operación; finanzas ejecuta reembolso tras aprobación. Excepciones y límites requieren otro ADR; por defecto ninguno. | RLS + validaciones server-side; historial del solicitante/verificador/aprobador y motivos; doble validación de concurrencia y cuenta; no aprobación tácita, no acciones irreversibles por permisos de UI solamente. |
| **D13** | Registrar **por separado** flete de ida, retorno, almacenaje y otros costos con comprobantes y responsable. **La empresa asume inicialmente los gastos operativos**, sin debitarlos de adelantos ni del precio original automáticamente; cualquier costo a cliente exige política contractual válida y aprobación de Supervisor/finanzas. | Ledger de gastos por pedido + unidad y comprobante, conciliación sin duplicaciones; costos no confirmados no justifican retención ni desbloquean reventa. |

## Decisiones complementarias propuestas (D08–D17, aún NO aprobadas)

| ID | Propuesta y defecto seguro | Desarrollo habilitado cuando se apruebe |
|---|---|---|
| D08 | **Sin mensaje preventivo D+12** de momento; alerta efectiva D+16, una por episodio; configurar cadencia adicional más adelante. No repetir ni enviar sin plantilla Meta aprobada y estado de Shalom actualizado. | F3-02B fin a fin, notificaciones Logística/vendedor/cliente sin duplicado; el mensaje D+15 existente no se altera. |
| D09 | Umbrales por etapa configurables **por cuenta**, sin sancionar el flujo normal. Propuesta inicial a revisar con operación: confirmado sin avance 48h; voucher validado sin iniciar embalaje 24h; tracking desactualizado 48h. **No activar hasta medir falsos positivos y acordar con Logística.** | AUD-05, AUD-06, AUD-09. |
| D10 | Obligatoriedad por etapa, nunca DNI para confirmar venta por sí solo. Propuesta: confirmación = cliente/contacto + producto + importe + dirección/destino disponibles según modalidad; pago = voucher/pago verificable; embalaje = detalles de envío. Sin nueva obligatoriedad hasta revisar el esquema y formulario reales. | AUD-04 y validación asistida. |
| D11 | Precio de nueva venta negociable (D06 aprobada); **sin porcentaje mínimo inventado**. Descuentos o precio inferior a costo recuperable requieren autorización expresa de Supervisor antes de reservar o vender. | F3-04C; campo de costo, margen, precio y aprobador. |
| D12 | Elegibilidad en **evaluación** de pedidos sin pago, parciales y pagados; **disponibilidad y reserva bloqueadas** hasta resolver pago/adelanto, entrega, propiedad y autorización. Pedidos cerrados/entregados excluidos automáticamente salvo proceso posventa independiente. | F3-04A/B. |
| D14 | Si reaparece cliente original: **parar toda venta no consumada**, revisar obligación contractual y disponibilidad; bloquear reserva de terceros y escalar a Supervisor. Nunca prometer restitución o devolución sin verificación de estado y derechos. | Guardas contra reventa concurrente y cancelación de reserva. |
| D15 | Inventario **por unidad o línea** con estados `in_review`, `available`, `reserved`, `sold`, `damaged`, `lost`; productos dañados/perdidos no disponibles. No reventa parcial sin verificación individual y conciliación de lo pendiente en pedido original. | Modelo físico, reserva única y nuevas ventas parciales. |
| D16 | No presuponer que Shalom pueda cambiar destinatario o entregar una lista exhaustiva de guías. **AUD-15 y reventa en destino apagados** hasta verificación de API/documentación, permisos y fuente completa; no simular soporte. | AUD-15 condicional y opción destino (solo con nuevo GO). |
| D17 | Incidencias históricas en **piloto por cuenta** y sin backfill ciego; Logística y Supervisor gestionan, Comercial ve solo lo autorizado. Reapertura con motivo y auditoría; permisos finales se validan con matriz de roles. | F3-01C. |

## Casos de aceptación transversales

1. Usuario Comercial no puede autorizar una operación que solicitó; Logística no autoriza reventa; Supervisor no puede eludir verificación física ni conciliación.
2. D+16 abre revisión, **no** cambia propiedad ni libera inventario.
3. Anticipo confirmado nunca se borra; una devolución se registra y concilia, nunca se infiere solo desde `refund_required`.
4. Ítem disponible se reserva atómicamente una sola vez; la aparición de recojo o suspensión del tracking impide nueva reserva y exige revisión humana.
5. Nueva venta conserva `order_id` propio y vínculo auditable con origen e ítems recuperados. No sobrescribir pedido, mensajes, voucher ni guía originales.
6. Cualquier pago ambiguo, entrega dudosa, guía cambiada tras llegada, falta de stock o insuficiencia documental **bloquea** autorizaciones y envíos automáticos.
7. Toda operación conserva cuenta, creador, validador, aprobador, fecha, motivo, evidencia, montos y eventos; exigir RLS, CSRF/Origin en mutaciones, idempotencia y prueba de concurrencia en CI y QA aislado.
8. Al activar, mantener Shalom/Olva existentes, Inbox, vouchers, pagos y estados productivos intactos, con flags por cuenta y piloto.

## Acta pendiente antes de codificar resoluciones financieras/reventa

- Aprobador de negocio (nombre/rol) y fecha; responsable de operaciones/logística y finanzas; revisión de condiciones comerciales/normativa local cuando afecte retenciones.
- Para D03: ¿devolución total como regla por defecto y retención solo excepcional documentada? ¿quién ejecuta reembolsos?
- Para D04: ¿solo retorno a almacén en primera versión, sin reventa en destino?
- Para D05: ¿Comercial solicita → Logística verifica → Supervisor decide, con ejecutor financiero separado?
- Para D13: ¿empresa asume costos iniciales, sin débito automático al cliente?
- Decidir D08–D17 por separado antes de convertir los valores propuestos en reglas exigibles.
- Documentar casos excepcionales y límites acordados; solo después transformar las decisiones en tareas de implementación y pruebas.

**NO-GO:** sin aceptación expresa de estas decisiones, ninguna función que devuelva/retenga dinero, cambie titularidad, reserve inventario o cree nueva venta queda autorizada. Sin merge, flags, migraciones o producción por este documento.
