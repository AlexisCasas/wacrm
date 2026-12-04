# WACRM F3 — mapa verificable de dependencias para un candidato mínimo

Estado: **ANÁLISIS ESTÁTICO / NO CANDIDATO EJECUTABLE**. Referencias: F3 SHA `e0eb66cb68448714a4437f2a8a902b76019e8542`; revisión productiva **reportada, no verificada en VPS**, `1719cfd049fd291b811bae5c92944b02276c3c94`. Este archivo no habilita migraciones, flags, deploy ni uso de datos reales.

## Grafo funcional / SQL

| Pantalla / capacidad | Dependencia de servidor y migraciones | Evidencia | Estado en un alcance estrictamente aditivo |
|---|---|---|---|
| Auditoría logística `/logistics-audit` | `src/lib/orders/incidents/inbox.ts`; `20261208000000_logistics_incidents.sql` (tablas, RLS, RPC de incidencias) | SQL 0800 crea solo estructuras, triggers y funciones nuevas F3; el servicio lee `order_confirmations` y `order_shipments` de la cuenta | **Primera candidata a aislar**, después de verificar permisos, dependencias y QA |
| Detección general | `20261209000000` + `20261210000000` | Solo funciones/tablas F3 y lecturas existentes; no corre automáticamente | Opcional para un primer corte de visualización; **sin ejecutarlo, la bandeja no generará incidencias nuevas** |
| Pedidos no recogidos `/logistics-audit/no-pickup` | Es la bandeja de incidencias filtrada `AUD-10`; datos AUD-10 requieren generador o carga autorizada | La ruta monta `<IncidentsWorkspace initialType="AUD-10" />`. `20261211000000` crea `shalom_no_pickup_evaluate` y `run_shalom_no_pickup_detection` | La **pantalla** puede presentarse sin activar detector, pero no debe anunciar detección automática. La migración 1100 agrega un trigger en **`order_shipments` existente** y backfill: requiere autorización y QA aparte |
| Cancelaciones tardías `/logistics-audit/late-cancellations` | `20261208000000` y `20261213000000` (solicitudes, tabla y RPC); `src/lib/orders/late-cancellation/service.ts` | En el SQL 1300 leído no se hallaron referencias directas a funciones/objetos `shalom_pickup_advisor`, pero **el manifiesto declarado sí depende de 1200** | No alterar/omitir dependencias del manifiesto por inferencia. Requiere un PR separado y test SQL para desacoplar 1300 de 1200 si se desea evitar el cambio de notificaciones. Solo solicitud, no aprobación/cancelación |
| Candidatos de recuperación `/logistics-audit/candidates` | `20261208000000`, `20261211000000`, `20261213000000`, `20261214000000`; `src/lib/orders/recovery-candidates/service.ts` | SQL 1400 llama a `shalom_no_pickup_evaluate(p_account,16,p_now)`, lee `late_cancellation_requests` y usa funciones de incidencias. Manifiesto incluye otras dependencias transitivas | **No aislar como si fuera independiente**: depende de 1100, cuyo trigger toca Shalom. Desacoplar exige cambio de código/SQL y validación del contrato; no hay reventa ni reserva |
| Aviso a asesor `20261212000000` | `20261211000000` y `notifications` | `DROP/ADD CONSTRAINT notifications_type_check` en tabla existente, añade tipo de aviso | **Fuera del primer candidato estrictamente aditivo** salvo aprobación y test de compatibilidad |
| Guardas de integridad `20261215000000`–`20261218000000` | RPC existentes de entrega, plantilla y vouchers | `CREATE OR REPLACE FUNCTION` en `mark_order_delivered_manual`, `begin_template_dispatch`, `mark_template_dispatch_sending`, `review_order_document`, `finish_template_dispatch`, `resolve_template_dispatch`, `associate_order_document` | **Separar del primer candidato** si no hay aprobación para cambiar comportamiento actual; no eliminar de stack global sin evaluar sus casos de seguridad |
| Navegación/roles | `sidebar.tsx`, `header.tsx`, `dashboard-shell.tsx`, F3 routes + F3 APIs | Rol `operational_role=logistics|supervisor`; account role `agent+`; flags por cuenta; RLS | Mantener permisos actuales y probar escenarios positivos/negativos. Acceso de `viewer` en área logística **no aprobado** |

## Orden de implementación recomendado (no ejecutado)

**A. Primero solo lectura / preparación.**
1. F3-00 en VPS: confirmar contenedor, imagen productiva, SHA y entorno QA aislado, no secretos/datos reales.
2. Congelar baseline real; cotejar todos los cambios productivos posteriores al SHA reportado, y preservar el historial vigente.
3. Dependencias de F3-01A y permisos: mapear referencias existentes, roles, RLS y switches; definir un candidato inicial para visualizar auditoría sin activar reglas.
4. Preparar rama independiente desde **SHA productivo confirmado**, y agregar solo rutas/UI/API y el modelo F3-01A estrictamente necesario. Esto será trabajo de implementación separado; **esta rama documental no contiene ninguna copia ni integración de código**.

**B. Validación del candidato mínimo en QA.**
1. Validar manifiesto ordenado y migraciones de Confirmados (`20261207000001`, `20261207000002`) + mínima F3 sobre base desechable sintética.
2. Probar RLS/PostgREST con varios usuarios de Logística y Supervisor, un Comercial, `viewer` y otra cuenta.
3. Probar las cuatro rutas y el alcance real de datos; no prometer que las cuatro están funcionales con una única migración.
4. Regresión de Confirmados, papelera, Procesado, Shalom, empaquetado, vouchers, cobros, Inbox, notificaciones y scroll.
5. Requerir autorización antes de **cualquier** acción de preparación/instalación en VPS QA; nunca usar el QA histórico que contenga datos reales.

**C. Incrementos posteriores solo con aprobación.**
- F3-02A, triggers y backfill sobre envíos existentes.
- F3-02B, tipo y restricción de notificaciones.
- F3-03A: posible desacople de dependencia 1200, sólo con pruebas.
- F3-04A: conserva dependencia real con D+16 y cancelaciones.
- Guardas 1500–1800: cambios en flujos productivos existentes, requieren aceptación del alcance.
- F3-03B / F3-04B / F3-04C: reglas de Keyler pendientes, no inventar negocio.

## Dictamen

**Primera partición técnicamente prometedora: F3-01A + bandeja de auditoría, con alertas/detección desactivadas.** Es una *hipótesis de diseño*, NO un binario listo. La pantalla de AUD-10 sería vista filtrada de incidencias existentes; sin detector no debe mostrarse como alerta activa. **Las cuatro pantallas NO pueden considerarse todas completas bajo el candidato mínimo sin nuevos cambios y pruebas.**

No se ha cambiado código productivo, PR #224, VPS, esquema ni datos; la única modificación de esta rama es documental. STOP a merge/deploy.
