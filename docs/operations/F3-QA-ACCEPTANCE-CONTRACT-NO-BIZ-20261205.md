# Fase 3 — Contratos de QA independientes de D03/D04/D05/D13

**Estado:** especificación de pruebas, no implementación. Fuente: planning funcional v0.2 (30/11/2026, pp. 3–12) y módulos WACRM F3 existentes. Preparado para avanzar mientras se responde el cuestionario de negocio; **ninguna elección de negocio se considera aprobada**.

## Principios y preparación

- Usar exclusivamente PostgreSQL/Auth/REST/Storage sintéticos en GitHub Actions o en QA aislado previamente certificado. Prohibido conectar a producción o reutilizar `parity-qa`.
- Fixtures mínimos: cuenta A y B; Comercial A, Logística A, Supervisor A, un usuario sin rol, Comercial B; pedido con pago confirmado, otro pago `recorded`, uno sin pago; Shalom en destino, en tránsito, entregado, guía corregida y Olva manual.
- Antes de cada escenario, guardar huella de `orders`, `order_confirmations`, documentos/vouchers, transacciones/ledger de pagos, `order_shipments`, eventos, conversaciones y notificaciones. Donde el escenario es solo lectura o solicitud, comprobar invariancia tras su ejecución.
- Probar roles en frontend **y** en rutas server/RLS. No aceptar una protección únicamente visual. Incluir CSRF/Origin, separación por cuenta, reintentos y solicitudes simultáneas.
- Lo que dependa de una decisión se deja marcado `PENDIENTE_BIZ`; no se implementa el efecto irreversible ni se escribe un test que invente una política.

## Casos de aceptación ya definibles sin decisiones adicionales

| Caso | Escenario y expectativa verificable | Componente | Evidencia requerida |
|---|---|---|---|
| SAFE-01 | Comercial A no consulta ni muta incidencias ni candidatos de cuenta B mediante IDs directos, filtros o endpoints. | F3-01/04A | RLS real PostgREST y test server |
| SAFE-02 | Un usuario sin rol no crea, asigna, resuelve, reabre ni descarta incidencias. | F3-01 | Test permisos API + funciones SQL |
| SAFE-03 | Dos llamadas simultáneas del detector para el mismo problema crean una única incidencia activa y no pierden eventos de historia. | F3-01B | Paralelismo SQL + índices únicos |
| SAFE-04 | Resolver una incidencia no modifica el pedido, pagos, voucher ni tracking; evidencia de resolución persiste. | F3-01A/C | Huellas antes/después + historial |
| SAFE-05 | Si la misma condición desaparece y reaparece, respetar reglas de reapertura y registrar causa/tiempo; no eliminar histórico. | F3-01B | Prueba repetida y carrera con cierre humano |
| SAFE-06 | No disparar automáticamente motor nuevo, alertas extra, mensajes ni devoluciones cuando feature flags F3 están desactivadas. | Todas | DB/REST con flags OFF |
| SAFE-07 | Un pedido en destino Shalom con fecha inequívoca D+15 no vence aún en F3-02A; D+16 requiere respuesta de Shalom actualizada. | F3-02A | Prueba con reloj Lima, fuentes y mensajes |
| SAFE-08 | Corregir guía después de primera llegada no reinicia silenciosamente el plazo ni genera una reclamación por guía ambigua; eliminar duplicados por episodio. | F3-02A | Historial de guías y evaluador |
| SAFE-09 | Error o respuesta incierta de Shalom no constituye evidencia de no recojo; entrega confirmada excluye detección. | F3-02A | Fixtures error/uncertain/delivered |
| SAFE-10 | Mensaje fallido/incierto no debe duplicarse con retry ciego; no enviar si cliente ya recogió o cambió guía. | F3-02B | Ledger con idempotencia, mocks Meta, sin envío real |
| SAFE-11 | Solicitud de cancelación tardía conserva voucher, pagos, mensajes de embalaje y eventos de seguimiento. | F3-03A | Huellas de tablas existentes |
| SAFE-12 | No permitir que F3-03A por sí sola anule, devuelva, cambie destinatario, detenga el seguimiento o borre evidencias. | F3-03A | SQL, backend, estados |
| SAFE-13 | En F3-04A, un candidato de reventa es solo `identified` y jamás una reserva ni un nuevo pedido; producto sin verificación física no se puede presentar como `available`. | F3-04A | Estado e invariancia |
| SAFE-14 | El evaluador de F3-04A excluye pedidos entregados, anulados, finalizados, con tracking detenido, guía ambigua o fecha no fiable. | F3-04A | Tabla de exclusiones y casos adversos |
| SAFE-15 | Repetir identificación produce el mismo candidato activo; al desaparecer condición se marca `superseded`, sin alterar el pedido original. | F3-04A | Concurrencia y huellas |
| SAFE-16 | Olva/Otras no heredan detección específica de Shalom; formularios de embalaje, boleta, pago, Inbox, DNI y seguimiento manual no cambian tras F3. | Regresión | Suite stack Olva/Shalom + Browser QA |
| SAFE-17 | F3-05B bloquea operaciones posteriores a cancelación según guards ya implementados, con pruebas de carrera de pago, entrega manual y voucher; no confundir solicitud con cancelación aprobada. | F3-05B | SQL concurrente y backend |
| SAFE-18 | Aplicación de migraciones a DB sintética con historia mixta Olva+F3 deja esquema coherente, `CREATE INDEX CONCURRENTLY` fuera de transacción y sin índices inválidos. | F3-05 | CI efímero y plan de despliegue separado |
| SAFE-19 | Workflow de imagen rechaza SHA no aprobado y huella de config divergente; checksum del paquete detecta modificación; nunca carga/despliega en PR. | #277/#278 | Contrato Actions y prueba offline |
| SAFE-20 | Con carga alta, backup no verificado, error 5xx, VPS QA compartida o historia de migraciones inesperada, se declara STOP/NO-GO. | F3-00/05 | Checklists firmadas antes de prod |

## Pruebas pendientes de decisión (sin resultado esperado inventado)

| Caso | Respuesta(s) necesarias | Por qué queda bloqueado |
|---|---|---|
| BIZ-01 | D03, D05 | Qué monto devolver, retener/aplicar, quién lo aprueba/ejecuta, estado de revisión financiera |
| BIZ-02 | D04, D05 | Si y dónde se recupera físicamente un producto y quién certifica disponibilidad |
| BIZ-03 | D05 | Quién solicita, verifica, aprueba y reabre cancelaciones/reventas |
| BIZ-04 | D13, D03 | Costos logísticos, quién los paga, desglose y política de afectación del adelanto |
| BIZ-05 | D08 | Preventivo D+12, escalamiento D+16, cadencia y destinatarios adicionales |
| BIZ-06 | D09, D10 | Umbrales por etapa y campos obligatorios, prevención de falsos positivos |
| BIZ-07 | D11, D12 | Precio mínimo, elegibilidad por adelanto y aprobaciones |
| BIZ-08 | D14, D15 | Reserva por unidad/pedido, vencimiento, pedido parcial y regreso del comprador original |
| BIZ-09 | D16 | Reventa desde agencia y conciliación de guías Shalom fuera de WACRM |
| BIZ-10 | D17 | Acceso a casos históricos, asignación/cierre/reapertura |
| BIZ-11 | D03/D04/D05/D13 y D11/D12/D14/D15 | Reserva transaccional y nueva venta vinculada con contabilidad, sin doble venta ni cargo duplicado |
| BIZ-12 | Aprobación del plan F3-05 | Activación por cuenta, piloto, aceptación operativa, criterios de rollback y cutover |

## Gates de verificación antes de marcar casos como PASS

1. Prueba realmente ejecutada (no solo descripción) y vinculada al SHA preciso en GitHub.
2. Tests que comprueban datos/invariantes, no solo presencia de UI o códigos HTTP.
3. Separación de identidad de usuario, cuenta y privilegios en backend y PostgREST.
4. Para BIZ, acta aprobada por negocio/operaciones/finanzas según corresponda; solo entonces escribir tests de efectos concretos.
5. Estado de evidencia permitido: `NO_EJECUTADO`, `PASS`, `FAIL`, `BLOCKED_BIZ`, `BLOCKED_QA`. No convertir un resultado de CI efímero en PASS de VPS.
6. Despliegue y activación por separado; el GO de merge/build no habilita dinero, reserva ni reventa.

**NO-GO Fase 3 completa** hasta que BIZ esté resuelto, haya código y pruebas ejecutadas para los módulos completos y se certifique el entorno de despliegue.
