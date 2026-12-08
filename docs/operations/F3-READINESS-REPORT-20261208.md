# Fase 3 — informe de preparación para despliegue (08/12/2026)

**Veredicto: NO-GO para desplegar o declarar la Fase 3 completa.** El código autorizado avanzó y pasa CI en bases desechables; faltan
decisiones de negocio, QA aislado, un plan de recuperación y la aprobación del orden de migraciones. No se tocó producción, no se fusionó nada,
no se creó ningún respaldo y no se envió ningún mensaje.

El PDF `WACRM_Fase_3_Propuesta_Funcional` (v0.2) **no estaba disponible** en el servidor y no se leyó; se usó la matriz del repositorio.
No hubo acceso a los audios del 05/12; se usaron los acuerdos D-NR-01..04 ya documentados.

## 1. Código y CI

| Rama / PR (draft) | SHA de código validado | Contenido |
|---|---|---|
| `planning/f3-full-scope-20261205` · #279 | `9cb22c56` | Fase 3 |
| `integ/f3-prod-line-20261208` · #307 | `02adfb62` | Lo anterior sobre la línea de producción (`6b31dc92`) |

Resultado en CI: **#279 `9cb22c56`: 10/10 PASS** (lint, tipos, suite completa en serie, build, migraciones en base limpia, SQL/RLS/concurrencia,
navegador y suites reales). **#307 `02adfb62`: todo PASS salvo las dos guardas de abajo** (`build-candidate` omitido). El commit de este informe
solo cambia documentos, el registro AUD y su prueba.

En #307 fallan **por diseño de la guarda** y por tanto **no ejecutaron su suite**:
- `Migration order alternatives…`: compara con el estado de producción del 04/12 (`759305fb`); producción cambió después esos archivos.
- `qa` (SHALOM-FIX-01): exige que un PR contra esa base no toque código de la aplicación.

No se modificaron para ponerlas en verde. Antes de desplegar hay que repetir el ensayo de orden de migraciones contra la línea actual.

## 2. Estado por bloque

| Bloque | Estado | Evidencia | Pendiente técnico | Pendiente de negocio |
|---|---|---|---|---|
| F3-01A/C incidencias y bandeja | Implementado, apagado | `logistics-incidents-test.sql`, carreras, suites reales | QA aislado, UAT | D17 |
| F3-01B reglas | **Parcial**: 01, 03, 07, 08, 14 en motor; 02 en carga masiva; 10 en F3-02A; 12 en F3-03A | `f3-aud-readiness-ledger.json` | 02 no se resuelve sola al asociar a mano | 04 (D10); 05, 06, 09 (D09); 11 y 13 (criterio y fuente); 15 (D16) |
| F3-02A detección D+16 | Implementado, apagado; **corregido** | `shalom-no-pickup-test.sql` | Reparar llegadas antiguas es una escritura en producción aparte | Confirmar con Shalom que las fechas sin zona son de Perú |
| F3-02B avisos | **Parcial** | Aviso interno al asesor | Sin evidencia de plantillas en Meta ni de entrega real | D08 |
| F3-02 bandeja D+20/D+30 | **Nuevo**, apagado | `non-pickup-tracking-test.sql`, carrera, Vitest | Sin prueba de navegador de esta pantalla ni enlace desde Confirmados | Ver §3 |
| F3-03A solicitud tardía | Implementado, apagado | `late-cancellation-test.sql` | QA aislado | — |
| F3-03 devolución registrada | **Nuevo**, apagado | `order-cancellation-refunds-test.sql`, Vitest | Sin prueba de navegador | Quién registra (hoy solo Supervisor) |
| F3-03B aprobar/rechazar | No activado (borradores) | `supabase/staged/` | Operación completa | D03, D05 |
| F3-04A candidatos | Solo evaluación | `recovery-candidates-test.sql` | QA aislado | D12 |
| F3-04B/04C reserva y reventa | No activado (borradores probados con ROLLBACK) | `supabase/staged/` | Operación, pantallas, caducidad, cliente original que reaparece | D03, D04, D05, D11–D16 |
| F3-05 cierre | **Pendiente** | CI desechable | QA aislado, candidato Docker, plan de recuperación | GO explícito |

## 3. Hallazgos de la integración

1. **Corregido.** Producción lee las fechas de Shalom sin zona como hora de Perú (SHALOM-FIX-A). Las reglas F3 descartaban esa forma, que es la
   que envía el proveedor: ningún envío real habría llegado a D+16/20/30. Ahora se acepta con base propia `local_timestamp` y solo si el
   instante guardado coincide con el texto. La deducción de la zona sale de dos respuestas reales y sigue sin confirmación del proveedor.
2. **Corregido (en #307).** El generador del candidato F3 pasaba 7 de las 9 variables de build de otras agencias: la imagen habría apagado
   retirar comprobante y reiniciar embalaje.
3. **Abierto, negocio.** La pantalla Shalom actual marca «En abandono» a los **20** días; D-NR-01 fija «En evaluación de oferta» a los 20 y
   «En abandono» a los 30. No se cambió la funcionalidad actual.
4. **Abierto, negocio.** Los pedidos con cierre administrativo o excluidos de la lista siguen apareciendo en la bandeja de no recogidos: ninguno
   de los dos acredita que el paquete se recogió.

## 4. Condiciones de NO-GO

1. Decisiones D03–D05 y D08–D17 sin firmar; los 11 controles de `f3-full-scope-release-gates.json` siguen en `approved=false`.
2. Sin entorno de QA aislado utilizable (el del servidor contiene datos reales).
3. Recuperación: el control exige respaldo y restauración probados y se pidió no crear respaldos nuevos. Aplicar las migraciones F3 sin un
   mecanismo de recuperación aprobado queda en **NO-GO**; el conflicto no está resuelto.
4. Orden de migraciones: `20261208…20261218` son anteriores a la última aplicada en producción; aplicarlas exige decidir `--include-all` o
   renumerar, y repetir el ensayo contra la línea actual (incluidas CPU-01/02, que viven en otra rama).
5. No hay imagen candidata: `f3-candidate-artifact.yml` está atado a `qa/f3-artifact-prep-20261205` y en GitHub solo existen 3 de las
   variables de build que exige (faltan las 9 de otras agencias).
6. Avisos F3-02B sin plantillas verificadas ni evidencia de entrega.

## 5. Para activar (después de un GO)

Cada módulo está apagado por cuenta: `non_pickup_case_settings.enabled`, `order_cancellation_refund_settings.recording_enabled`, además de los
interruptores F3 previos. Ninguno tiene pantalla de activación.
