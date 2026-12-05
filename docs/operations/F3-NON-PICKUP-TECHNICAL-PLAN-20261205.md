# WACRM Fase 3 — Planning técnico: bandeja D+20/D+30, roles, retorno y cierre

**Fecha:** 05/12/2026 · **Estado:** diseño, no implementación ni aprobación de cambios productivos. Basado en decisiones confirmadas D-NR-01..04 y la aclaración confirmada sobre visibilidad compartida para Logística; contrato funcional: `docs/operations/F3-NON-PICKUP-FUNCTIONAL-PLAN-20261205.md`.

**Exclusión:** sin cambios en la plantilla/fotografía adicional de embalaje, su facturación, envío o comportamiento.

## 0. Inventario previo y guardas

1. Congelar SHAs base de #262/#277/#278/#279; revisar migraciones concurrentes y la rama de integración vigente. PR #279 permanece draft.
2. Reutilizar el QA sintético que está en GitHub; **certificar antes el QA de VPS** en solo lectura y garantizar DB/Auth/Storage/credenciales/red separados. No usar `parity-qa` con datos reales.
3. Inspeccionar tablas `order_shipments`, `order_shipment_arrivals`, eventos, estados manuales, `order_confirmations`, `order_cancellations`, `order_finalizations`, `order_logistics`, RLS y roles. Buscar rol/capacidad real de Cobranza y no asumir nombres.
4. Tomar como restricciones inmutables los cron y mensajes Shalom D+15, detección AUD-10 D+16 y la condición anterior de abandono D+20. **Nunca reinterpretar silenciosamente el abandono del tracking D+20 como cierre comercial D+30.**
5. No tocar lógica Shalom/Olva/Inbox/pagos/voucher ni las políticas monetarias al introducir filtros.

## 1. Paquetes ordenados

| Paquete | Tarea técnica | Contrato / gate |
|---|---|---|
| NR-00 | Inventario de fuente de llegada y permisos reales, matriz de compatibilidad D+15/D+16/D+20/D+30, política de históricos y condiciones de stock | No inventar fechas; definir `reliable_arrival`; PASS QA de solo lectura. |
| NR-01 | Proyección de **antigüedad** por cuenta/pedido/guía/episodio y fecha Lima, con etiquetas calculadas `review_offer` D+20 y `abandonment_review` D+30; excluir no recogidos no demostrables | No tocar estados comerciales/logísticos ni escribir sobre tracking; la llegada D+0 usa primer dato fiable, después de corregir guía revisar ambigüedad. |
| NR-02 | Modelo separado de **gestión**: `in_review`, `offered`, `referred`, `in_return`, `returned`, `resolved`; historial append-only, responsable, motivo, notas/evidencia, `row_version` y `request_key` | Activar solo con feature flag OFF inicial; estados no sobrescriben tracking; `resolved` es único criterio de salida de activos. |
| NR-03 | RPC server-side, roles/áreas y RLS por cuenta: usuarios habilitados de Logística consultan/filtran y, según capacidad, ofertan/derivan; Cobranza coordina condiciones comerciales; Logística verifica retorno; Supervisor excepciones/cierre autorizado/reapertura; validaciones también en DB | No confiar en botones UI; impedir cross-account, elevación de permisos, cambios simultáneos y doble resolución. |
| NR-04 | API/Bandeja **compartida** en Confirmados «Seguimiento de no recogidos», visible para todos los usuarios autorizados de Logística de la misma cuenta; filtros de agencia/antigüedad/responsable/estado y vista histórica | Paginación, índice por cuenta y fecha; límites de consulta; sin lectura masiva/PII innecesaria; sin mensajes automáticos nuevos. |
| NR-05 | Gestión informativa de gastos, solicitud de resolución financiera y devolución **registrada** (no pagos Yape ejecutados por sistema) | Auditoría de montos y comprobantes; revisión normativa/contrato; no auto-retener ni recalcular adelantos. |
| NR-06 | Modelo F3-04B/C de retorno físico, inspección, disponibilidad, reserva exclusiva y nueva orden vinculada | **Bloqueado** hasta aprobar reglas físicas, titularidad, costo, autorizaciones y conciliación; no vender por etiqueta. |
| NR-07 | Pruebas de DB/RLS/PostgREST y browser en QA sintético; registros D+19/20/29/30, guías cambiadas, stock, concurrencia, regreso de cliente original, histórico | Ningún PASS genérico sustituye evidencias por escenario; sin afectar Shalom/Olva. |
| NR-08 | Integración única, dry-run migraciones, verificación VPS/capacidad, restauración y rollback, piloto por cuenta y GO explícito | Sin merge ni despliegue hasta QA integral, aprobación, seguridad y plan de recuperación. |

## Matriz de acceso compartido (aclaración confirmada)

| Perfil/capacidad | Ver y filtrar casos | Ofertar/derivar | Confirmar retorno | Dinero/reventa |
|---|---|---|---|---|
| Logística de la misma cuenta con acceso al módulo | **Sí** | Sí, con permiso operativo, actor y trazabilidad | Solo operador verificador autorizado, con evidencia | No automáticamente |
| Cobranza habilitada en el módulo | **Sí** | Sí | Solo con verificación logística | Decisiones según política y aprobación correspondiente |
| Supervisor habilitado | **Sí** | Según capacidades | Según verificación física | Excepciones autorizadas |
| Otras cuentas o sin acceso | **No** | No | No | No |

**Importante:** «para todos» significa todos los usuarios habilitados de Logística **en la misma cuenta**, no cualquier usuario de WACRM. Reutilizar permisos existentes, sin inventar un rol Cobranza. QA: dos operadores logísticos comparten filtro y pueden derivar con registro de actor; otra cuenta obtiene cero datos; no hay elevación de permisos económicos ni stock.

## 2. Modelo recomendado (borrador, sujeto a auditoría del esquema)

- Vista o query `non_pickup_eligibility` (nombre provisional) que **lee** la primera llegada fiable de la guía actual; calcula `arrival_day_lima`, `days_since_arrival`, `age_bucket` y `eligibility_reason`. Una observación sin fecha de Shalom fiable queda `requires_review`. Nunca fuerza un avance de estado comercial.
- Tabla `non_pickup_cases`: `account_id`, `order_id`, `shipment_identifier_version`, `arrival_reference`, `management_status`, `assigned_user_id`, `opened_at`, `resolved_at`, `row_version`. Un caso activo por cuenta/pedido/episodio según auditoría; decidir qué ocurre si se corrige la guía después de una llegada.
- Tabla `non_pickup_case_events` inmutable: `account_id`, `case_id`, `actor`, `action`, `old_status`, `new_status`, `reason`, `evidence_ref`, `created_at`; FK por cuenta. Separar notas de evidencias digitales y restringir descarga.
- Tabla de idempotencia `non_pickup_case_requests` con `request_key` única por cuenta/acción y parámetros; no aceptar replays con payload distinto. Funciones `SECURITY DEFINER` limitadas y `search_path` fijado, permisos mínimos, CSRF/Origin y autorización de usuario del lado servidor.
- Tablas opcionales de gastos/retornos en un paso posterior: comprobantes, costo de ida/vuelta, decisión financiera aprobada, responsable; **no** ejecutar dinero ni emitir mensajes.
- En retorno/reventa, unidad física identificable, `physical_verified_at` y responsable, reserva atómica e índice único de reserva activa, nueva orden `resale_order_id` y vínculo con orden de origen. No activar hasta cerrar D03/04/05/11/12/13/14/15.

## 3. Reglas de cálculo y presentación

- **D**: día local `America/Lima` de la llegada verificada; fecha D = día cero. En D+20 mostrar `review_offer`; en D+30 mostrar `abandonment_review`. No usar días desde creación ni desde confirmación.
- Si la entrega es efectiva, finalización/cancelación o guía/fecha conflictiva, mostrar situación verificable y bloquear nuevas etiquetas de no recogido; historiales anteriores se conservan.
- Un caso puede tener **edad D+35** y estado de gestión `offered`, `in_return` o `returned`. Mostrar ambos; permanecerá en activos mientras `management_status != resolved`.
- D+20/D+30 = indicadores internos, **no** disparadores de avisos a clientes ni personal, transferencias, stock, devolución, reventa ni estado de abandono del proveedor.
- D+15 (notificación existente) y D+16 (incidencia) se mantienen sin duplicar; el legado D+20 de Shalom no se modifica hasta tener prueba de compatibilidad. Documentar posible coexistencia de ambos vocabularios en UI.

## 4. QA y aceptación técnica

| Prueba | Esperado |
|---|---|
| D+19 23:59 vs D+20 00:00 (Lima) | Sin etiqueta / `review_offer` con fuente fiable; D+29 / D+30 similar |
| Dato de llegada ausente, formato no reconocido, guía corregida tras llegada | `requires_review` o no elegible; nunca inventar fecha ni liberar producto |
| Entregado, cancelado, finalizado y viaje fuera de destino | No nuevo caso activo por falsa antigüedad |
| Oferta, derivación, retorno iniciado, retorno confirmado | Sin salida de activos y sin modificación de `order_shipments`, `order_payments` |
| Solucionado, consulta histórica y reapertura | Salida de activos solo por resolución; evento conservado y motivo obligatorio |
| Cobranza vs Logística vs Supervisor / cuenta ajena | Acciones restringidas en DB; 401/403/404 según contrato, cero fuga |
| Repetir POST y llamadas simultáneas | Una transición y un evento por solicitud, versión consistente |
| Regresiones existentes de Shalom, Olva, vouchers, Inbox y pagos | Sin cambios y PASS |
| Gastos no acreditados, adelanto discutido, stock no verificado, regreso cliente | Revisión humana, ninguna operación financiera ni reventa automática |
| Migraciones en DB limpia y desde historial real (solo simulación primero) | Sin choque de timestamps, locks acotados, RLS e índices correctos, rollback ensayado |

## 5. Dependencias y decisiones abiertas

- **Decidido:** fecha desde llegada (D+20/D+30); gestión Cobranza / verificación Logística / excepciones Supervisor; cancelación normal con devolución registrada, no recogido bajo revisión; cierre exclusivamente «Atendido/Solucionado».
- **No decidido:** rol exacto Cobranza en Supabase, tratamiento de históricos, disponibilidad de fecha para Olva, autorizaciones monetarias específicas, reventa directa en agencia, precios excepcionales, retención de adelantos y efectos jurídicos del abandono.
- **F3-01/F3-03/F3-04 original sigue pendiente:** no marcar completo por implementar solo esta bandeja.

**Restricciones de esta actualización:** sin desplegar, sin merge, sin modificar la VPS, sin ejecutar SQL, sin encender flags, sin tocar plantillas/fotografía de embalaje.
