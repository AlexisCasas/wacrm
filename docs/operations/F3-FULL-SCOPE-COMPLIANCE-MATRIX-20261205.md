# Fase 3 WACRM — contrato de cumplimiento integral del planning v0.2

**Fuente de negocio:** `WACRM_Fase_3_Propuesta_Funcional(2).pdf`, TechUp/WACRM, 30 noviembre 2026, versión 0.2, pp. 2–12. **Objetivo confirmado por el dueño del producto el 05/12/2026:** cumplir **todo** el planning, no presentar la entrega parcial como Fase 3 concluida.

**Estado de partida:** PR #262 (integración sobre Olva, CI 9/9), #277 (artefacto, contrato+CI PASS), #278 (registro workflow aislado, CI PASS). Son PR abiertos y en draft, **no mergeados**. Ni la VPS QA real ni producción fueron certificadas, y no existe aún artefacto Docker candidato. La aprobación de CI no prueba el funcionamiento productivo.

> **Actualización funcional confirmada (05/12/2026):** el dueño del producto aprobó D-NR-01..04 (20/30 días desde llegada a destino, filtro compartido por todos los operadores habilitados de Logística de la misma cuenta; Cobranza coordina/Logística confirma retorno/Supervisor excepciones, cancelación normal con devolución registrada vs no recogido con evaluación de costos, salida de activos solo al marcar Atendido/Solucionado). Véanse [planning funcional](F3-NON-PICKUP-FUNCTIONAL-PLAN-20261205.md) y [planning técnico](F3-NON-PICKUP-TECHNICAL-PLAN-20261205.md). **Esto no aprueba retenciones, cargos, reventa ni despliegue.** Excluir modificación de plantilla/fotografía de embalaje. Las propuestas D03–D17 conservan pendientes las decisiones no cubiertas por esas cuatro aprobaciones.

> **Actualización 08/12/2026:** estado, evidencia y NO-GO vigentes en [F3-READINESS-REPORT-20261208.md](F3-READINESS-REPORT-20261208.md). El PDF v0.2 no estaba disponible en el servidor y **no se leyó**; las páginas citadas vienen de la versión anterior de esta matriz, que se usa como referencia provisional.

## Acuerdos D-NR-01..04 (audios del 05/12) — cumplimiento al 08/12/2026

Fuente: el texto de los acuerdos documentado en este repositorio. Los audios **no** se escucharon en esta sesión.

| Acuerdo | Qué hace hoy WACRM (apagado por cuenta) | Prueba | Falta |
|---|---|---|---|
| D-NR-01: 20/30 días desde la llegada a destino | D+20 «En evaluación de oferta», D+30 «En abandono», días de Lima; D+19 no aparece | SQL y navegador | La pantalla Shalom productiva sigue mostrando «En abandono» a los 20 días; no se cambió. Sin regla de transición entre ambas |
| D-NR-02: bandeja compartida de Logística de la misma cuenta | Logística y Supervisor ven y derivan los mismos casos; Comercial, visor y otra cuenta no | SQL (RLS) y navegador | UAT con usuarios reales |
| D-NR-03: Cobranza coordina, Logística confirma retorno, Supervisor excepciones; cancelación normal con devolución registrada | Retorno con evidencia y estado del paquete; reapertura y cierre excepcional solo Supervisor; devolución registrada sin mover dinero | SQL y navegador | No existe rol «Cobranza» en WACRM: su coordinación queda fuera del sistema; el registro de devolución es solo de Supervisor |
| D-NR-04: solo Atendido/Solucionado sale de pendientes | Retornado, recogido tarde y cierre administrativo permanecen; solo «Solucionado» sale | SQL, coexistencia y navegador | — |

## Definición de terminado (no negociable)

**FASE 3 COMPLETA =** cada fila de esta matriz implementada o excluida mediante **decisión explícita de alcance**, con casos de aceptación probados en QA aislado con datos sintéticos, evidencias de seguridad/concurrencia/RLS y regresiones Shalom/Olva/Inbox/pagos; decisiones de negocio aprobadas; migraciones validadas contra el esquema real; backup y recuperación probados; despliegue único autorizado con Claude Code; humo, piloto por cuenta y observación productivos PASS. Hasta entonces: **NO-GO para declarar cierre de Fase 3 completa**.

No se puede omitir F3-03B / F3-04B / F3-04C para adelantar el calendario y seguir llamándolo alcance integral.

## Matriz de trazabilidad del planning

| Ref. | Criterio del planning (página) | Código/evidencia Git actual | Estado para cierre 100% | Próxima acción |
|---|---|---|---|---|
| F3-00 | Auditoría técnica, baseline, QA aislado (12) | F3-VPS-QA-CERTIFICATION-AUDIT; scripts read-only; CI desechable | **PENDIENTE prueba real** | Certificar separación de DB/Auth/Storage/red/credenciales, datos sintéticos y capacidad VPS; sin ejecutar pruebas en producción |
| F3-01A | Registro de incidencias, evidencia, responsables, historial, reapertura (3–4,12) | Migración y UI F3; #262 CI PASS | **IMPLEMENTADO / sin QA VPS** | Verificar acciones, RLS, auditoría, no pérdida, reapertura y filtros contra backend real |
| F3-01B | Catálogo AUD-01…AUD-14; AUD-15 condicional (5) | `LOGISTICS-DETECTION-F3-01B.md`: AUD-01,03,07,08,14 en el motor; 02 desde la carga masiva (registro y resolución); 10 y 12 en F3-02A/03A; 04,05,06,09,11,13 preparadas y apagadas (`20270105000000`), sin criterio aprobado | **PARCIAL** | Cerrar criterios, fuentes, umbrales, reglas y pruebas individualizadas; AUD-10 debe trazarse a F3-02A en vez de duplicarse; AUD-12 a F3-03A |
| F3-01C | Bandeja operativa con gestión, responsable, acciones y trazabilidad (4,12) | Bandeja F3 y roles, pruebas de stack #262 | **IMPLEMENTADO / sin QA VPS** | UAT real con roles y cuentas; confirmar asignación, cierre, reapertura y evidencia |
| F3-02A | Primera llegada confirmada, 15 días completos, D+16 y no duplicación (6) | `LOGISTICS-NO-PICKUP-F3-02A.md`: D+16, guía estable, datos fiables, apertura explícita; flag apagada | **IMPLEMENTADO / sin activación ni QA VPS** | Certificar fecha real de Shalom y D+16 (Lima), cambios de guía, entregue, resync, idempotencia |
| F3-02B | Avisar Logística, vendedor y cliente; plantilla aprobada; D+12 opcional (6,12) | Alerta D+15 existente (Logística/Supervisor); aviso interno al asesor D+16; recordatorios al cliente D+12/D+16 con registro, bloqueos, reintentos, estados de Meta y pantalla (`20270110000000`, `LOGISTICS-NO-PICKUP-NOTIFICATIONS-F3-02B.md` §7). SQL, concurrencia, extremo a extremo con WhatsApp simulado y navegador | **IMPLEMENTADO y probado en CI / envío bloqueado**: sin decisión D08, sin plantilla verificada en Meta, sin envío real ni UAT | Decidir D08 y convivencia con D+15; verificar o crear plantillas en Meta; UAT con envío a números de prueba |
| F3-02C | Bandeja de no recogidos D+20/D+30 compartida, gestión humana y retorno con evidencia (D-NR-01..04) | `20270101000000_non_pickup_tracking.sql`, rutas `/api/orders/non-pickup/*`, pantalla `/logistics-audit/non-pickup-aging`, enlace desde Confirmados; `non-pickup-tracking-test.sql`, `non-pickup-prod-line-coexistence-test.sql` (en #307), carrera de dos sesiones, Vitest y navegador (`scripts/qa/f3-browser`) | **IMPLEMENTADO y probado en CI desechable / apagado por cuenta, sin UAT ni QA VPS** | UAT con roles reales; confirmar con Shalom la zona de sus fechas; decidir la convivencia de «En abandono» (Shalom, 20 días) con la etiqueta D+20 |
| F3-03A | Detección y solicitud de cancelación tardía con motivo y conservación de pagos/guía/evidencias (7,12) | F3-03A y UI, guardas F3-05B | **IMPLEMENTADO y probado en navegador (CI) / sin QA VPS** | UAT por todos los estados, concurrencia de anulación/pago, solicitud vinculada a pedido |
| F3-03R | Cancelación normal, tardía y no recogido: decisión sobre el adelanto (Sí/No/Pendiente) y registro de la devolución hecha fuera de WACRM, con comprobante (D-NR-03, D03) | `20270102000000` + `20270103000000_advance_refund_decisions.sql`, `/logistics-audit/advances`, panel en el pedido anulado; `advance-decisions-test.sql`, carreras `AD_RACE_*`, navegador | **IMPLEMENTADO y probado en CI / apagado; sin UAT** | Pantalla para conceder Cobranza; mecanismo de autorización de retención |
| F3-03B | Evaluación, autorización/rechazo, recuperación/efectos y cierre trazable (7,12) | `20270108000000` (observaciones y decisión versionada) y `20270111000000` (ejecución de una aprobación reutilizando la anulación productiva); `late-cancellation-decisions-test.sql`, `late-cancellation-execution-test.sql`, carreras y navegador | **IMPLEMENTADO / bloqueado**: decisiones y ejecución apagadas por cuenta, sin aprobadores | Quién aprueba y quién ejecuta; política de retención; UAT |
| F3-04A | Evaluación de candidatos y estado informativo (8,12) | F3-04A y UI; desde `20270111000000`, «Buscar candidatos ahora» (solo a pedido de Logística/Supervisor, sin cron) | **IMPLEMENTADO solo evaluación / apagado**; apartar candidatos sigue bloqueado | UAT; no confundir candidato con mercancía disponible |
| F3-04B | Verificación física, disponibilidad, reserva exclusiva y gestión de retorno/en destino (8,12) | `20270104000000`, y `20270111000000` para retornos de pedidos anulados tarde (mismo flujo, sin D+20/D+30); SQL, carrera `RU_RACE_HOLD`, navegador | **IMPLEMENTADO para retornos / apagado**; sin venta desde agencia | D13/D14/D15; unidad por línea en pedidos multiproducto; UAT |
| F3-04C | Nueva venta vinculada con order_id propio, precio acordado, conciliación y no sobrescritura (8–9,12) | Propuesta inmutable (precio original, negociado, vínculo a un pedido nuevo) y, desde `20270109000000`: reaparición del cliente original, gastos registrados, libro por caso (cobrado, adelanto, devuelto, gastos, D+20/D+30) | **PARCIAL**: solo preparación; la venta está bloqueada en la base (`authorization_pending`, `legal_conditions_pending`) | Autorización de venta, condiciones legales, D11–D15, conciliación |
| F3-05 | Cierre integral, PR/CI, QA aislado, backup, piloto por cuenta, rollback, despliegue Claude (12) | Integración CI #262 PASS; listas de release y #277/#278 | **PENDIENTE** | No pasar a producción antes del cierre funcional, migraciones/QA/VPS y GO explícito |

### Catálogo AUD completo que debe trazarse antes de cerrar F3-01B

| Código | Función acordada (p. 5) | Estado documental actual / dependencia |
|---|---|---|
| AUD-01 | Voucher sin pedido | Implementado en motor |
| AUD-02 | Match ambiguo | Registrado desde la carga masiva y resuelto al asociar a mano (`aud02-record.ts`, `aud02-resolve.ts`); apagado por defecto. Si otra persona de Logística la tiene tomada, queda abierta |
| AUD-03 | Error OCR | Implementado en motor |
| AUD-04 | Datos incompletos | **Preparado y apagado** · falta D10 (campo obligatorio por etapa) |
| AUD-05 | Confirmado sin avance | **Preparado y apagado** · falta D09 (horas) y aprobar qué cuenta como avance |
| AUD-06 | Voucher sin embalaje | **Preparado y apagado** · falta D09 (horas) |
| AUD-07 | Plantilla fallida | Implementado en motor |
| AUD-08 | No encontrado Shalom | Implementado en motor |
| AUD-09 | Tracking desactualizado | **Preparado y apagado** · falta D09 (horas) |
| AUD-10 | No recogido | Implementado **en F3-02A**, no duplicar en motor general |
| AUD-11 | Pago incierto | **Preparado y apagado** · falta la definición financiera |
| AUD-12 | Cancelación tardía | Implementado **en F3-03A**, verificar integración en bandeja y ciclo |
| AUD-13 | Asociación duplicada/incongruente | **Preparado y apagado** · falta aprobar las señales |
| AUD-14 | Entregado con saldo pendiente | Implementado en motor |
| AUD-15 | Guía Shalom ausente del sistema | **Condicional fuera del catálogo base**: requiere fuente autorizada y completa de Shalom (D16) |

Regla: las declaraciones «implementado en motor» no equivalen a «automático en producción»; las funciones requieren llamadas y flags, y falta QA VPS. D09/D10 son propuestas a aprobar, no condiciones de bloqueo arbitrarias que se puedan inventar.

### Reglas preparadas y apagadas: criterio pendiente (08/12/2026)

`20270105000000_logistics_policy_detection.sql`, con su propio ejecutor (`run_logistics_policy_detection`, solo `service_role`). Desde `20270106000000`: pantalla de criterios, simulación sin escritura y ejecutor periódico (ruta con secreto, **sin cron programado** y apagado por servidor, cuenta y regla).
No hay plazo, campo ni señal por defecto; una regla no se puede encender sin su criterio **y** la referencia de quién lo aprobó.
**Ninguna se da por terminada.** El motor de AUD-01/03/07/08/14 no cambió. Desde `20270107000000` esos cinco detectores tienen simulación sin escritura y pueden usar el mismo ejecutor, con su propio interruptor por cuenta (apagado, solo operador).

| Código | Qué detectaría | No marca | Decisión exacta que falta |
|---|---|---|---|
| AUD-04 | Campo vacío exigido desde una etapa: DNI, departamento, descripción o guía Shalom | DNI al confirmar (la base lo impide); guía en otras agencias; entregados y cerrados | D10: qué campo, desde qué etapa. No bloquea ninguna acción |
| AUD-05 | Confirmado sin voucher, paso logístico, envío, agencia elegida ni pago, pasadas N horas | Cualquiera con una de esas señales; anulados; ocultos de la lista | D09: N, y si esa definición de «avance» vale |
| AUD-06 | Voucher validado y embalaje sin iniciar, pasadas N horas | Modalidad sin embalaje (`voucher_direct`), Olva/otras agencias, paquetes que Shalom ya mueve | D09: N. Si otras agencias necesitan su propia regla |
| AUD-09 | Guía Shalom sin respuesta correcta hace N horas | «No encontrado» (AUD-08), detenidos, suspendidos, entregados, otras agencias; no corre con el circuito de Shalom abierto | D09: N (no menor que el intervalo real de consulta) |
| AUD-11 | Pago registrado que nadie confirmó ni rechazó, pasadas N horas (una incidencia por pago) | Pagos confirmados o rechazados; pedidos anteriores al corte de saldo confiable. No toca saldos | Definición de «pago incierto» y N. Si hay otras fuentes (extracto, pasarela), WACRM no las tiene |
| AUD-13 | (a) WACRM suspendió el seguimiento porque el voucher contradice la guía; (b) la misma guía en dos pedidos vivos | Archivo repetido (el operador puede permitirlo) y asociaciones manuales | Aprobar una o ambas señales como «incongruente» |

Los valores 48 h / 24 h / 48 h de la propuesta D09 **no** se cargaron en ningún sitio.

Para D10: un pedido confirmado es **inmutable** en la base. Un DNI, departamento o descripción vacíos no se pueden completar después en el
pedido, así que esas incidencias solo las cierra una persona. Solo la guía Shalom puede completarse y quedar registrada como resuelta.

## Decisiones de negocio bloqueantes — requerir firma, no asumir

| ID | Decisión precisa a obtener | Qué desbloquea |
|---|---|---|
| D03 | **Confirmada 08/12** (parcial): decisión Sí/No/Pendiente editable por Logística, Supervisor y Cobranza; devolución total o parcial; «No» no autoriza retener. **Falta:** quién autoriza una retención | F3-03B, 04C y conciliación |
| D04 | **Confirmada 08/12** (parcial): D+20 evaluación y D+30 abandono no autorizan reventa, cambio de titularidad ni retención; el producto vuelve a almacén y se verifica. **Falta:** autorización de venta | F3-04B/04C |
| D05 | **Confirmada 08/12** (parcial): Logística, Supervisor y Cobranza gestionan el seguimiento y la decisión del adelanto. **Falta:** separación de funciones, límites y apelación | F3-03B, 04B/C, permisos de `dismiss` |
| D13 | Gastos de envío, devolución, almacenaje, quien los asume y trazabilidad | F3-04B/C y conciliación |
| D08 | Recordatorio D+12, cadencia y escalamiento | F3-02B |
| D09 | Plazos de incidencias por etapa y cuenta | AUD-05/06/09 |
| D10 | Campos obligatorios por etapa; DNI faltante no bloquear confirmación | AUD-04 |
| D11 | Política precio mínimo/negociación y aprobaciones | F3-04C |
| D12 | Elegibilidad de pedidos pagados/parciales/sin pago | F3-04A/B/C |
| D14 | Cliente original aparece luego de reservar/revender: resolución y garantía física | F3-04B/C |
| D15 | Multiproducto, daños, pérdidas y reventa parcial | Modelo inventario F3-04B/C |
| D16 | Fuente de guías faltantes y posibilidad real de cambiar destinatario | AUD-15, reventa en destino |
| D17 | Históricos, permisos/áreas para asignar, cerrar y reabrir | F3-01C |

**Este documento no aprueba decisiones.** D03/D04/D05 se actualizan con lo que el dueño del producto confirmó por escrito el 08/12/2026; lo que no dijo sigue pendiente. D08–D17 siguen propuestas, no aprobadas. El PDF v0.2 no estuvo disponible.

## D03 / D05: quién puede hacer qué (implementado, 08/12/2026)

«Cobranza» no existe como rol técnico: es un permiso por persona y por cuenta (`advance_collections_members`), que solo un owner/admin
concede con `set_advance_collections_member`. No tiene pantalla. La correspondencia con un rol definitivo queda pendiente.

| Operación | Logística | Supervisor | Cobranza | Comercial / viewer / otra cuenta |
|---|---|---|---|---|
| Ver seguimiento de no recogidos y adelantos | Sí | Sí | Sí | No |
| Registrar y rectificar la decisión del adelanto | Sí | Sí | Sí | No |
| Registrar una devolución realizada (decisión «Sí», pagos conciliados) | Sí | Sí | Sí | No |
| Anular un registro de devolución | No | Sí | No | No |
| Confirmar pagos | sin cambios | sin cambios | No por este permiso | sin cambios |
| Verificar el producto retornado | Sí | No | No | No |
| Reservar o liberar | Sí | Sí | No | No |
| Preparar la propuesta de venta | Sí | Sí | Sí | No |
| Retener dinero, vender o disponer de mercancía | nadie | nadie | nadie | nadie |

Separaciones **no acordadas** y por decidir: la misma persona puede decidir y registrar la devolución; anular, verificar y reservar se
dejaron en el criterio más restrictivo.

## Orden de ejecución para llegar al 100%, sin producir regresiones

1. **Congelar contrato de alcance:** revisar y aprobar esta matriz y cerrar decisiones bloqueantes en un ADR de negocio; registrar excepciones explícitas, no borrar requisitos del planning.
2. **F3-00 + baseline:** inspección *autorizada* de VPS en solo lectura, QA aislado con datos sintéticos. No reutilizar `parity-qa` que contenía datos reales. Revisar capacidad antes de correr carga.
3. **F3-01 auditoría completa:** completar las reglas viables, diseñar/validar D09/D10 y fuente de pagos, garantizar catálogo de incidentes y bandeja con RLS, responsabilidades, reapertura y trazabilidad. AUD-15 se atiende solo si Shalom provee una fuente completa autorizada, o se documenta exclusión aprobada.
4. **F3-02 alertas completas:** validar formato real de fecha Shalom, D+16 y mensajes a las tres partes. D+12 solo si D08 aprobado. Pruebas de plantilla Meta, reintentos, estados dudosos y baja por recojo.
5. **F3-03B cancelación:** después de aprobar D03/D05, construir autorización, tratamiento físico/financiero por estados, revisión de saldo y auditoría; nunca borrar eventos históricos.
6. **F3-04B/C recuperación:** después de D03/D04/D05/D13 y D11/12/14/15 según casos, implementar inventario físico, reserva transaccional, disponibilidad/retorno, nueva venta con order_id propio, precio/gastos y conciliación, bloqueo a doble venta y a recojo posterior.
7. **F3-05 integral:** CI de ambos flujos Shalom/Olva, PostgREST/RLS real en QA sintético, E2E Browser, simulación de concurrencia, historia de migraciones y medición SQL productivas en solo lectura autorizadas; revisar índices CONCURRENTLY fuera de transacción, backup/restauración y compatibilidad del rollback; imagen con paridad NEXT_PUBLIC; piloto por cuenta, monitoreo y GO explícito para Claude Code.
8. **Cierre:** checklist firmada por negocio y técnico, evidencias de casos de aceptación, documentación operativa y despliegue único controlado, sin habilitar operaciones irreversibles hasta tener reglas aprobadas.

**No combinar este planning de negocio con PR #278 (infraestructura de build).** Sin merge, cambios VPS, migraciones, habilitación de flags ni despliegue al registrar este documento.

> **Estado técnico 07/12/2026:** F3-03B, F3-04B y F3-04C siguen en esquema borrador, sin migración activa, sin aprobación comercial y sin despliegue. Los CI desechables no sustituyen QA VPS certificado ni un GO de negocio.
>
> **08/12/2026:** D03 y las partes seguras de F3-04B/C pasaron a migraciones propias (apagadas, sin desplegar). Los borradores en `supabase/staged` no se promovieron.
>
> **08/12/2026 (cierre funcional):** los dos borradores de observaciones de cancelación tardía pasaron a `20270108000000`; los borradores de reservas físicas y vínculo de reventa siguen sin promover.


## Diferencias que siguen abiertas frente al alcance (09/12/2026)

- **F3-04B/C multiproducto (D15):** el producto retornado se verifica y reserva como **un paquete por pedido**, no por línea. Sin D15 no se definió venta parcial.
- **F3-04C:** no existe operación de venta (bloqueada en la base): faltan autorización, condiciones legales y D11–D15.
- **F3-01B:** AUD-04/05/06/09/11/13 apagadas sin criterio; AUD-15 sin fuente autorizada y completa de Shalom.
- **F3-02B:** envío bloqueado (D08, convivencia D+15/D+16, plantillas sin verificar). El aviso al asesor no tiene ejecutor.
- **D03:** nadie puede registrar una retención; falta quién la autoriza.
- **Cobranza:** el permiso se concede por función de base de datos, sin pantalla.
- **PDF v0.2 y audios del 05/12:** no disponibles; contrastar la fuente original sigue pendiente.
