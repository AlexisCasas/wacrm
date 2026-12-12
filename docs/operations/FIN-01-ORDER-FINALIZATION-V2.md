# FIN-01 — Finalización formal de pedidos V2

**Fecha:** 2026-12-12 · **Estado:** diseño técnico documentado, sin implementación ni despliegue.
**Base técnica:** `be310dbe24bb6a9253bd9a00a4a2e55ff90f4f17` (imagen productiva identificada en WACRM_FIN_AUD_01, corte 00:21 Lima). Es el candidato de PR #325 (`9090f200`) más el workflow de construcción de PR #326. No asumir que main es producción; revalidar SHA y objetos instalados con Claude Code antes de implementar/desplegar. No se confirmó ledger completo de migraciones en la auditoría. Este documento no publica cifras financieras, clientes ni datos productivos privados.

## 1. Decisiones funcionales aprobadas

| ID | Regla |
|---|---|
| D01 | Finalizar desde voucher validado, incluso sin guía o seguimiento Shalom; lo habitual es en destino. |
| D02 | Si hay saldo, mostrar el importe calculado y exigir confirmación explícita de que el cobro se completó; registrar solo el saldo confirmado faltante. No cobrar dinero ni invocar banco. Reconciliar automáticamente los cierres históricos bajo la regla de negocio aprobada y los controles de FIN-07. |
| D03 | Detener seguimiento Shalom al cerrar. |
| D04 | Logística y Supervisor pueden finalizar antes de destino. |
| D05 | Solo Supervisor puede reabrir. |
| D06 | Mantener botón y estado formal «Finalizar pedido» / «Finalizado». |
| D07 | Excluir finalizados del seguimiento de no recogidos y auditoría logística: cierre formal no es incidencia atípica. |

La finalización es el término de responsabilidad logística, NO una declaración de entrega física. Preservar el último estado del transportista y el historial de pagos y mensajes. No modificar el estado real de Shalom a delivered si no existe evidencia. Mantener el flujo manual de otras agencias separado de su estado de transporte y de la entrega manual. El cierre formal debe operar también sin shipment; no crear una guía ficticia.

## 2. Inventario de código vigente y puntos de integración

| Superficie | Referencia en base auditada | Acción de diseño |
|---|---|---|
| Cierre e interfaz | src/components/inbox/finalize-order-button.tsx; src/app/api/orders/logistics/orders/[orderId]/admin-close/route.ts; supabase/migrations/20261229000000_order_admin_closure.sql; docs/post-fix02/admin-close-order.md | Extender contrato de cierre, GET/POST coherentes, preservar registros originales. |
| Finanzas | src/lib/orders/payments/service.ts; supabase/migrations/20261204000018_order_payments_model.sql y 20261204000019_order_payment_rpcs.sql; docs/operations/ORDER-PAYMENTS-PR06.md | Reusar ledger, cálculo y auditoría; no escribir paid_confirmed directamente. |
| PR-06 | supabase/migrations/20261204000021_order_finalization_pr06.sql; src/lib/conversations/finalized-return.ts | Conservar entrega+pagado como hecho independiente; coordinar retorno sin duplicar ni pisar decisiones humanas. |
| Shalom | src/lib/orders/shalom/{service,poller,customer-message,voucher-message}.ts; supabase/migrations/20261204000011_order_shipments_rpcs.sql, 20261220000000_shalom_auto_register_validated_voucher.sql, 20261223000000_shalom_prioritize_due_tracking.sql | Revisar últimas redefiniciones de registro, claim, apply, refresh, corrección, release y autorregistro; exclusión por cierre vigente. |
| Fase 3 | supabase/migrations/20261211000000_shalom_no_pickup_detection.sql, 20270101000000_non_pickup_tracking.sql, 20270105000000_logistics_policy_detection.sql, 20270106000000_logistics_policy_runner.sql, 20270107000000_logistics_engine_runner.sql, 20270120000000_logistics_history_audit.sql, 20270121000000_logistics_audit_exclude_balance.sql | Centralizar exclusión, revisar todos los consumidores incluyendo avisos y tareas pendientes; no eliminar histórico. |
| Otras agencias | src/app/api/orders/logistics/orders/[orderId]/manual-status/route.ts; supabase/migrations/20261231000002_olva_receipt_meta_delivery_guard.sql | No sustituir transition_manual_carrier_status ni confundir processed/finalized manual con cierre formal. QA de regresión. |

La auditoría confirmó que el cierre actual no cambia pagos o shipments, permite saldo y no bloquea seguimiento activo; el GET omite algunas restricciones SQL. La UI usa finalized para cierre y entrega; el predicado de policy ya excluye cierres por existencia de fila, pero otros consumidores no. Todas las referencias deben contrastarse con las últimas definiciones efectivas, no editar migraciones ya instaladas.

## 3. Contrato funcional y datos

**Propuesta técnica:** mantener `order_admin_closures` append-only (una fila original por pedido); añadir eventos append-only de cierre/reapertura con cuenta, pedido, generación/version, actor autenticado, fecha, motivo cuando corresponda, referencia al pago y resultado de routing. Una proyección de estado vigente (o derivación determinista del último evento) debe ser la única autoridad de `is_order_formally_closed(account, order)`. Para los cierres legados sin eventos, la fila original equivale a generación inicial cerrada. No eliminar ni actualizar la fila original para reabrir; refinalizaciones crean eventos nuevos y no chocan con la PK antigua. Protección contra UPDATE/DELETE/TRUNCATE por roles no autorizados; RLS por cuenta y acceso operativo, escritura vía RPC de backend únicamente. Nombres de objetos nuevos son orientativos hasta FIN-02/06.

Estados de dominio independientes:
- Formal: open → closed → open (reopen) → closed (nueva generación).
- Financiero: unpaid / partially_paid / paid / not_tracked, según ledger vigente.
- Transporte: último logistic_status observado, tracking_state y motivo de detención; delivered es terminal y no se inventa.
- Routing: commercial / logistics / shared según reglas existentes y decisión humana más reciente.

El cierre exige pedido visible de la cuenta, flag logística y pagos para la función V2, rol operativo logistics o supervisor y account_role owner/admin/agent, voucher asociado de kind voucher con status validated, estado logístico voucher_validated/packing/ready_for_dispatch, no cancelado ni excluido. No exige embalaje, guía, despacho o llegada. Si ya cerrado, retry idempotente, no segundo pago. Pago sin modelo, moneda no soportada, revisión financiera pendiente o discrepancia: rechazo seguro, resolver por flujo financiero existente antes de cerrar; no fallback al cierre antiguo que omite pago.

**Pendiente de ratificación funcional:** permitir cierre explícito de pedidos físicamente entregados que todavía no tengan cierre formal y mostrar «Entregado» en lugar de «Finalizado» si falta cierre formal. Se propone permitirlo para no bloquear el cobro, pero no forma parte literal de D01-D07; no ejecutar reconciliación masiva de entregados sin cierre ni cambiar su etiqueta hasta definirlo. Conservar transición PR-06 física+pagada y su semántica interna; revisar qué UX prevalece. La reapertura de formalmente cerrados que estén físicamente entregados no debe reactivar tracking; definir comportamiento visual de estos casos junto con la decisión anterior.

## 4. FIN-02 — Contrato financiero y transaccional

GET admin-close (sin caché) devuelve elegibilidad y reason, estado de cierre/versión, total, confirmado, saldo, currency, indicador de revisión pendiente y snapshot/version de precio y finanzas. POST acepta clave idempotente, snapshot esperado y confirmación explícita de cobro total si saldo positivo; actor/cuenta derivados de sesión, nunca del body. El servidor calcula con numeric(12,2); valores monetarios en JSON como decimal exacto, no floats de cliente. No se permite un importe libre ni marcar pago por simple apertura del modal.

Bajo bloqueo, revalidar todos los requisitos y recalcular `max(price - sum(confirmed), 0)`, comparando con la proyección order_financials; una discrepancia no se oculta. Si snapshot de saldo/total cambió, devolver conflicto stale y pedir nueva confirmación; replay de una operación ya completada devuelve su resultado. Si saldo cero, no insertar pago. Si saldo > 0, registrar y confirmar ese importe con kind balance (full si no había confirmado ninguno), source propuesto `formal_close`, método/operación/evidencia nulos si desconocidos y nota de declaración del operador; capturar fecha de confirmación y declaración, no asumir verificación bancaria. Si fecha de cobro exacta no se conoce, aplicar el tratamiento explícito de fecha desconocida de FIN-07 también al flujo nuevo o solicitar fecha declarada; nunca presentar la hora de cierre como hecho bancario. El voucher logístico no es por sí solo comprobante financiero.

Reusar register_order_payment / confirm_order_payment o extraer helpers internos equivalentes conservando invariantes, permisos, hooks y eventos. Verificar paid_confirmed, saldo cero y estado paid después de registrar. Una respuesta de negocio ok:false de cualquier sub-RPC debe abortar transacción completa (no basta devolver JSON de error después de escribir). Una sola transacción para ledger, cierre, invalidación de seguimiento, exclusiones durables y routing. No realizar POST a APIs de proveedor en la transacción. Dejar tareas externas cancelables mediante fencing/outbox; no prometer deshacer mensajes ya enviados.

**Concurrencia:** la base usa claves advisory distintas para order_logistics_lock y order_payments_lock, además de order_shipments_lock y lock de fila de conversation_routing. No basta tomar una sola. FIN-02 debe inventariar orden de adquisición de locks en pago, corrección de total, cancelación, voucher, shipment, autorregistro, retorno y poll; fijar un orden global compatible y probar interbloqueos con operaciones paralelas antes de habilitar. Usar claves idempotentes por cuenta/pedido/generación/operación, unique constraints y verificación de fingerprint en retries. Serializar incluso dos pedidos que comparten chat sin adquirir locks cruzados en orden opuesto. Evitar duplicar eventos de PR-06/retorno; un evento formal por transición efectiva.

## 5. FIN-03 — Shalom y mensajes

- Al cerrar shipment active/requires_attention, detener con motivo específico `formal_close`, conservar logistic_status/guía/eventos, limpiar next_poll_at, claim_token y lease_until, resolver alertas aplicables. Reusar lógica de stop_order_shipment o helper interno autorizado; revisar si permite ese actor/flag y no dejar operaciones parciales. No tocar shipments delivered ni stopped por otra causa (salvo limpiar una programación inválida con evidencia). Sin shipment: éxito sin crear fila.
- Excluir cierre vigente de claim, refresh manual, registro/corrección y autorregistro por voucher, activación de reemplazos, tareas históricas de recuperación. Antes de aplicar un poll, revalidar cierre + token + versión; si se cerró, registrar ignored sin tocar estado, sin reprogramación. Un release tardío tampoco puede crear next_poll_at. Eliminar posibilidad de volver a active por otra ruta.
- Bloquear avisos logísticos automáticos (llegada, no recogidos, alertas relacionadas) y cancelar/suprimir pendientes auditadamente. Revisar claims, selección y guard inmediato previo a dispatch; los envíos ya aceptados por proveedor y llamadas en vuelo no pueden retirarse, registrar resultado sin reactivación ni reintento después del cierre. Mantener mensajes manuales y comunicaciones comerciales ajenas al cierre.
- No cambiar límites proveedor, intervalos, flags globales ni cron por esta fase. Métrica: reducción de active elegibles, no asumir equivalencia directa con llamadas ahorradas.

## 6. FIN-04 — Fase 3 y auditoría

Un solo predicado de cierre vigente debe aplicarse al motor, policy, candidatos, no pickup, alertas y avisos; revisar también consultas históricas y vistas. Resolver incidencias operativas abiertas mediante motivo propuesto `pedido_finalizado` conservando eventos y su estado anterior. No borrar incidencias, avisos enviados, pruebas, devoluciones, reembolsos, unidades recuperadas ni decisiones humanas. Si existe una incidencia con proceso independiente irreversible (cancelación tardía/reventa/reembolso en curso), tratar como excepción explícita antes de ejecutar reconciliación; nunca ocultar obligaciones financieras o físicas de estos flujos. No generar nuevas incidencias logísticas durante cierre vigente ni reetiquetar cierre como atípico. Al reabrir, reevaluar reglas aplicables sin duplicar incidencias ni mensajes ya enviados. Mantener auditoría histórica y trazabilidad consultables. No alterar funcionalidades de pedidos abiertos.

## 7. FIN-05 y FIN-06 — UI, permisos, reapertura

Modal: mostrar total, pagos confirmados, saldo, checkbox «Confirmo que el cliente ha pagado la totalidad del pedido» si hay saldo, consecuencias (cierre, detener consultas y avisos, exclusión, retorno condicional). Sin saldo: indicar pagado sin crear pago. Si stale/pendiente/error, no informar éxito; refrescar datos y volver a confirmar. Mostrar Finalizado formal y conservar detalle del último estado del transportista. GET y SQL deben usar la misma regla de elegibilidad; ocultar para no autorizados, doble clic protegido. Revisar ambos puntos de entrada Inbox/Logística y flujo manual sin alterar semántica ajena.

Reapertura: Supervisor únicamente, motivo obligatorio y auditado (propuesta 1–500 caracteres, sin caracteres de control). Nuevo evento con generación/version; recalcular estado operativo, devolver a Logística si corresponde sin sobrescribir decisión humana posterior o routing de otro pedido; restablecer únicamente tracking detenido por este cierre, si guía válida, cuenta habilitada y no entregado, sin inventar guía ni revivir stopped manual/otro motivo. Reprogramar una sola consulta con nueva versión/claim; si requires_attention previo, restaurarlo y evaluar con criterio existente. Rehabilitar reglas logísticas y avisos solo si corresponde sin reenviar los anteriores. No revertir pagos por reabrir; corrección/anulación financiera por flujo Supervisor auditado. Si después de cerrar se anula un pago o se corrige precio y surge saldo, no borrar cierre ni auto-registrar nuevo cobro: diseño propuesto de revisión supervisada visible, sin reactivar por sí solo Shalom; definir tratamiento de este caso en FIN-02/06. Repetir cierre tras reapertura genera nueva transición, calcula saldo actual y no duplica pagos.

## 8. Routing y PR-06

Cierre formal conserva retorno inmediato a Comercial si no queda otro pedido operativo; si existe, conservar routing (kept_other_orders), mismo chat e historial. Si ya Comercial o no hay chat, no forzar transición. Verificar chat shared y cambios humanos concurrentes. Revisar definición de otro pedido operativo para que use cierre vigente, cancelación/exclusión y entrega física sin perder obligaciones de cobro; compatibilidad con PR-06 y pedidos históricos not_tracked. El retorno automático PR-06 conserva gracia y semántica de entrega+pagado, pero debe reconocer cierre formal vigente para no bloquear otros retornos ni volver a mover un chat ya devuelto. No falsificar order_finalizations ni order_manual_deliveries para lograr retorno. Probar multi-pedido, cierre concurrente y reapertura con nueva confirmación.

## 9. FIN-07 — Reconciliación histórica (ejecución separada)

Autorizada como regla de negocio, no ejecutada en FIN-01. La existencia de un cierre histórico sustenta una **declaración operativa de cobro**, no verificación bancaria. No aplicar a entregados sin cierre, ni inferir cobro por voucher/estado Shalom. El universo se recalcula en VPS en modo lectura con corte explícito; no usar cifras congeladas del chat.

A. Preflight: verificar versión/schema/flags, moneda (modelo de pagos solo PEN; no confiar en default_currency de cuenta), saldo exacto por pedido y pagos confirmed, revisión/recorded, correcciones, reembolsos, cancelados/excluidos, duplicidad, cierre vigente, tracking/claims, incidencias. Contar por cuenta, sin PII y sin agrupar monedas distintas. Conciliar discrepancia de totales entrega física y consulta pendiente next_poll_at; separar ausencia de shipment de requires_attention.
B. Dry-run determinista por pedido: generar manifest interno con corte, fingerprint, generación, importe, acción, causa de exclusión y resumen; sin escrituras ni mensajes. Revisar saldos y pagos en revisión antes de aplicar. Si hay evidencia posterior contradictoria (anulación, corrección, reembolso), retener para revisión en vez de asumir cobro.
C. Diseño financiero histórico: source propuesto `historical_formal_close` (dentro de límite actual 30 caracteres); referencia a cierre, fecha de cierre, fecha real de registro y actor técnico autorizado/operador que aprueba, sin atribuirle al actor original un pago que no registró. **paid_at actual es NOT NULL** y representa momento declarado de pago; diseñar migración aditiva para fecha desconocida (p.ej. nullable exclusivamente para origen explícito + validación y adaptación de consumidores), o modelo de precisión/procedencia equivalente que no convierta fecha sustituta en fecha real. Verificar efectos en reportes, exports, paid_at financiero y PR-06. No inventar método, operación ni voucher. Reutilizar ledger y eventos, no hacer UPDATE masivo del saldo. Si no hay mecanismo honesto compatible, no ejecutar FIN-07D hasta resolverlo.
D. Aplicación, tras FIN-08 y preflight actualizado: cuenta autorizada, manifest aprobado, tandas acotadas, transacción por pedido, revalidación de fingerprint bajo locks, skip stale y excepciones. Pago histórico positivo solo por saldo pendiente, sin duplicar si ya pagado; detener active/requires_attention, preservar delivered y stopped ajenos, impedir futuros registros incluso sin shipment; excluir incidencias aplicables. No crear un cierre original duplicado ni rerutear retroactivamente conversaciones por reconciliación; respetar nuevos pedidos/decisiones. Cada acción con clave estable por cierre y operación; reejecución produce cero cambios adicionales. No transmitir WhatsApp.
E. Postcheck: manifest vs resultados, saldo cero en elegibles, delta exacto en ledger, excepciones trazables, cero claims/polls futuros elegibles de cierre vigente, no cambios en entregados terminales, no nuevos avisos/incidencias de cerrados; ninguna modificación fuera del universo. Comprobar recálculo/reportes y repetir dry-run. Correcciones financieras mediante anulación/corrección auditada, no borrado.

## 10. Plan y gates

| Fase | Alcance | Gate antes de avanzar |
|---|---|---|
| FIN-01 | Este diseño, decisiones, inventario y matriz QA | PR documental revisado, sin runtime/migraciones. |
| FIN-02 A–E | Cálculo, ledger, atomicidad, locks, idempotencia, trazabilidad | SQL/QA sintético de pagos y rollback. |
| FIN-03 A–E | Stop, next_poll, exclusiones, avisos, carreras | QA cron/claim/apply/refresh/autorregistro y mensajes sin proveedor real. |
| FIN-04 A–E | Policy, incidencias, no pickup, avisos, histórico | QA Fase 3 y no regresión pedidos abiertos. |
| FIN-05 | Modal, GET/POST, permisos y actualización UI | Browser QA de cierre, stale y errores. |
| FIN-06 A–E | Eventos, supervisor, reactivación segura, routing, UI | QA de reapertura/refinalización y multi-pedido. |
| FIN-07 A/B/C | Preflight lectura, manifest/dry-run, excepciones | Revisión del manifest; sin mutaciones reales. |
| FIN-08 | Integración, CI, artefacto inmutable, preflight y despliegue Claude Code | PASS checks, compatibilidad instalada, smoke/health/rollback. |
| FIN-07 D/E | Aplicación y postcheck en VPS | Autorización operativa del manifest vigente; registro de resultados y cero duplicados. |

Implementaciones incrementales en ramas/PR sobre base productiva revalidada, migraciones nuevas con IDs no colisionantes, pruebas locales/CI con datos sintéticos y sin llamadas reales. Activación por cuenta y kill switch propuestos: no exponer lógica incompleta ni permitir fallback que viole D02/D03/D07. No desplegar fases parciales; integrar todas las protecciones antes de activar. Rollback de imagen/flag preserva ledger/eventos y exclusiones de cierres ya ejecutados (no volver a un binario que reanude workers sin guard durable); definir compatibilidad de rollback previo a publicación. Sin merge a main, despliegue, cambios de flags, ejecución de RPC, ni reconciliación en FIN-01.

## 11. Matriz mínima de aceptación (pruebas futuras, no ejecutadas en FIN-01)

| ID | Escenario | Resultado |
|---|---|---|
| T01 | Sin voucher / no validado / de otro pedido | Rechazo sin writes. |
| T02 | Voucher validado sin shipment, packing o sin embalaje | Cierre permitido, sin guía ficticia. |
| T03 | Origen, tránsito, destino, not_found | Permitido; stop si corresponde; último estado intacto. |
| T04 | Pago parcial, saldo exacto incluyendo decimales | Solo pago faltante confirmado y saldo cero. |
| T05 | Sin pago / ya pagado | Pago completo declarado / cero pagos nuevos. |
| T06 | Sin confirmación, stale, recorded pendiente, moneda discrepante o not_tracked | Rechazo sin cierre/pago parcial. |
| T07 | Cancelado/excluido, Comercial/viewer/sin área/cross-account | Rechazo consistente UI/API/SQL. |
| T08 | Doble click, timeout/retry, dos operadores | Un pago y un cierre, replay estable. |
| T09 | Pago simultáneo, cambio de precio, cancelación o fallo tras registrar | Serialización/rollback, sin sobrepago ni deadlock. |
| T10 | active y requires_attention | stopped por cierre, sin next_poll/lease/claim, sin alertas nuevas. |
| T11 | Poll/dispatch iniciado antes de cerrar | Resultado tardío no reactiva ni reprograma; mensaje ya aceptado se conserva sin retry. |
| T12 | Registro, refresh, corrección, autorregistro, recuperación de cerrado | Sin reactivación ni nuevas consultas. |
| T13 | No pickup, policy, auditoría histórica, incidencias abiertas | Excluir de trabajo vigente, resolver aplicables, conservar historial; no tocar procesos independientes. |
| T14 | Dos pedidos mismo chat, shared, chat sin routing, decisión humana | Retorno condicional sin duplicados ni pisar decisión posterior. |
| T15 | Logístico reabre / supervisor sin motivo / supervisor con motivo | Rechazo / rechazo / reapertura auditada. |
| T16 | Reapertura active anterior / delivered / stopped ajeno / sin guía | Solo reactivar si elegible y detenido por cierre; sin inventar guía. |
| T17 | Refinalización y pagos históricos | Nueva generación, saldo real, no pago duplicado. |
| T18 | PR-06, Olva, voucher y pedidos abiertos | Regresión sin cambios no aprobados. |
| T19 | Histórico sin cierre, ya pagado, pendiente, anomalía | Excluir sin cierre, no duplicar, reconciliar elegible, retener anomalía. |
| T20 | Reconciliación rerun/stale/rollback parcial | Cero duplicados, manifest comprobable, skip stale y no WhatsApp. |
| T21 | Entregado sin cierre formal / corrección después de cerrar | Cubrir decisión funcional pendiente; no fabricar cobro ni retorno. |
| T22 | RLS, ejecución directa, privilegios y flags OFF | Sin escalamiento, sin cierre antiguo bypass; datos conservados. |

## 12. Pendientes explícitos y riesgos

- Confirmar decisión sobre etiqueta Entregado y cierre de entregados sin cierre (sección 3), y manejo de saldo reabierto por corrección posterior.
- Revalidar ledger de migraciones por objetos, compatibilidad y fuente de moneda; no confundir fechas de nombres de migraciones con despliegue.
- Resolver semántica de paid_at desconocido y actor de reconciliación antes de escribir dinero real.
- Verificar alcance real de incidencias abiertas independientes, orden de locks y fencing de envíos externos.
- Seguridad/credenciales y ledger: actividades independientes; no incluir secretos ni valores productivos en PR público.
- FIN-01 no demuestra que los cambios funcionen: no se han ejecutado tests de aplicación ni migraciones; gates corresponden a fases posteriores.

Referencias de continuidad: PR #325/#326; docs/post-fix02/admin-close-order.md; docs/operations/ORDER-PAYMENTS-PR06.md; WACRM_FIN_AUD_01 (informe privado, solo lectura). Las decisiones D01–D07 sustituyen únicamente la política de cierre anterior, no el historial ni contratos ajenos.
