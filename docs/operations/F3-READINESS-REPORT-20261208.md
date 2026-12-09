# Fase 3 — informe de preparación para QA integral (08/12/2026, tercera ronda)

**Veredicto: NO-GO para desplegar o declarar la Fase 3 completa.** CI en verde no autoriza despliegue. No se modificó la base ni el
contenedor productivo, no se fusionó nada, no se creó ningún respaldo y no se envió ningún mensaje.

El PDF `WACRM_Fase_3_Propuesta_Funcional` (v0.2) **no estaba disponible** y no se leyó; los audios del 05/12 tampoco se escucharon. Se usó la
matriz del repositorio y el texto documentado de D-NR-01..04.

## Actualización: F3-01B, reglas AUD pendientes (08/12/2026)

- AUD-04, 05, 06, 09, 11 y 13: **preparadas y apagadas** (`20270105000000`). Ninguna aceptada ni terminada; criterio pendiente de cada una en la
  [matriz](F3-FULL-SCOPE-COMPLIANCE-MATRIX-20261205.md). Las migraciones F3 pasan de 17 a **18**; donde este informe dice 17, describe la ronda anterior.
- CI desechable en verde: #279 `0e97514e` (11) y #307 `ccac2c35` (16). En la línea productiva se probó que AUD-06 ignora la modalidad sin embalaje
  y que un pedido cerrado administrativamente no se marca.
- Nada ejecuta las detecciones (ni este motor ni el de AUD-01/03/07/08/14): no hay cron ni ruta, y los criterios no tienen pantalla.
- Sin medir: coste de lectura sobre datos reales. Sin QA VPS ni UAT. El PDF v0.2 sigue sin estar disponible. **NO-GO** se mantiene.

## 1. Código y CI (ambos PR en borrador)

| Rama / PR | Base | SHA de código validado | Resultado |
|---|---|---|---|
| `planning/f3-full-scope-20261205` · #279 | (sin cambio) | `edb48c90` | 11 PASS, 1 omitido, 0 fallos |
| `integ/f3-prod-line-20261208` · #307 | `fix/olva-meta-delivery-20261208` (`bd9a6069`) | `f26ba28d` | 16 PASS, 1 omitido, 0 fallos |

El omitido es el job que solo corre cuando `CI` falla. Los commits posteriores a esos SHA solo cambian documentos.

**Producción avanzó otra vez el 08/12** (otra sesión): `wacrm-app:olva-fix-bd9a60690938`, con `20261231000002`. #307 incorpora esa línea.

### Tercera ronda: D03, D04 y D05

| Commit | Contenido |
|---|---|
| `1ec1a94f` | D03: decisión del adelanto con historial, permiso limitado de Cobranza, devoluciones para las tres áreas, guarda de cierre |
| `55448716` | D04: verificación del retorno, reserva exclusiva, propuesta de venta; sin operación de venta |
| `9f7c8c35`, `edb48c90` | Corrección de tipos (lo detectó la CI) y pruebas de navegador de D03/D04/D05 |

Pruebas: SQL con ROLLBACK (`F3_ADVANCE_DECISIONS_PASS`, `F3_RECOVERED_UNITS_PASS`), carreras `AD_RACE_DECISION`, `AD_RACE_REFUND`,
`RU_RACE_HOLD`, 12 casos de navegador, unitarios y build. Todo en runners de GitHub con datos sintéticos. La matriz de permisos está en la
[matriz funcional](F3-FULL-SCOPE-COMPLIANCE-MATRIX-20261205.md).

**Cambio de comportamiento sobre F3-03 (nunca desplegado):** una devolución ya no se registra sin decisión «Sí», no supera el monto previsto
y la pueden registrar las tres áreas.

## 2. Las dos guardas que estaban en rojo en #307

| Guarda | Diagnóstico | Qué se hizo |
|---|---|---|
| Orden de migraciones | Describía producción como `759305fb`; en esta línea su precondición no puede cumplirse | En #307 se sustituye la comparación `include-all`/renumeración por la sonda sobre la producción actual (§4). La mitad de preservación ahora compara con `ffaa1379`, lista **cada línea productiva que F3 elimina** (`supabase/release/f3-approved-edits.json`) y corre en todo PR. En #279 la guarda original sigue igual |
| `SHALOM-FIX-01` | Es la guarda de una reparación ligada a la rama `release-four` (prohíbe código de aplicación). La base de #307 era esa rama, que ya no es la línea productiva | No se tocó. #307 apunta a la rama que corre en producción y su parte de regresión (SQL y Vitest de Shalom, logística, pagos y agencias) corre en `f3-prod-line-regression.yml` con todas las migraciones |

Lo que `SHALOM-FIX-01` hacía y **no** se repite en #307: reconstruir la base sin la reparación para reproducir el fallo y probar sus rollbacks.

Además se encontró una guarda debilitada por trabajo anterior de F3: `shalom-h1-qa.yml` se había partido en pasos por archivo y **dejaba de
ejecutar** `queue-priority.qa.test.ts` y `notice-delivery-review.test.ts`. Se restauró la versión productiva y pasa.

## 3. Lo nuevo

- **AUD-02:** al asociar un voucher **a mano**, la incidencia se toma y se resuelve con las RPC existentes (historial `created → assigned →
  resolved`, repetir no duplica). No se cierra si la asociación es automática o rechazada, ni si otra persona de Logística la tiene tomada
  (un Supervisor sí). Un fallo de auditoría no revierte la asociación. Probado contra pila real (3 casos) y 8 unitarios.
- **Navegador:** 10 casos. Se suman cancelaciones tardías (solicitud única, sin anular ni pagar ni escribir al cliente; Comercial, otra
  cuenta y otro origen rechazados) y candidatos (solo lectura, apartar bloqueado, aislamiento, pantalla apagada).
- **AUD-04/05/06/09/11/13:** ninguno tiene regla confirmada, así que no se construyó nada. Fuentes y decisión que falta, en la matriz.

## 4. Migraciones contra la producción actual

`supabase/ci/f3-prod-line-order-probe.sh` (solo GitHub Actions) reconstruye producción con los archivos posteriores a la línea Olva, cada uno
con el checksum registrado al aplicarse.

| Comprobación | Resultado |
|---|---|
| Las 17 migraciones F3 aplican encima | Sí; **`20261210000001` requiere `supabase_admin`** |
| Objetos productivos | 4064; 0 eliminados, 8 cambiados (7 funciones con guardas de pedido anulado y `notifications_type_check`) |
| Orden producción→F3 frente a F3→producción | Esquema idéntico |
| Pendiente de #305 antes o después de F3 | Esquema idéntico |
| 17 suites F3 y las de la línea productiva | PASS (5 suites F3 como dueño de la tabla, porque desactivan un trigger) |

La sonda no mide bloqueos ni duración sobre datos reales; `20261210000001` usa `CONCURRENTLY` y va fuera de transacción.

**Hallazgo ajeno a F3, sin corregir:** el árbol del repositorio no reproduce producción en 10 objetos (reconciliación silenciosa de Shalom,
CPU-01 y CPU-02). Una reconstrucción de la base desde el repositorio los perdería.

## 5. D+16, D+20 y D+30 frente a la llegada de Shalom

D+16 (F3-02A) y la bandeja D+20/D+30 usan **el mismo evaluador y la misma fecha de llegada**, en días de Lima
(`non-pickup-day-boundaries-test.sql`: 15 no vence; 16 sí; 20 y 29 «En evaluación de oferta»; 30 «En abandono»). La regla productiva de 20
días no se tocó y coincide con D+20 en las fechas actuales.

Diferencias conocidas, sin corregir:
- Filas anteriores a SHALOM-FIX-A guardadas como medianoche UTC: la regla productiva marca `abandoned` **un día antes** que la bandeja.
- Shalom envía la hora sin zona y se interpreta como hora de Perú; **el proveedor no lo ha confirmado**. Si fuera UTC, las llegadas escritas
  entre 00:00 y 04:59 se contarían con un día de retraso.

## 6. QA aislado en la VPS: **NO-GO**

No hay pila de QA en ejecución, `parity-qa` contiene datos reales y el servidor no tiene margen. Detalle en
[F3-VPS-QA-CERTIFICATION-AUDIT.md](F3-VPS-QA-CERTIFICATION-AUDIT.md). El QA sigue en GitHub Actions.

## 7. Imagen candidata (construida, no desplegada)

Construida en un runner de GitHub desde #307, con la huella de configuración pública, arranque sin red verificado y artefacto con
`SHA256SUMS` (7 días). Para `f26ba28d`: ejecución `47984307697`. Cada commit nuevo genera otro artefacto; **solo vale el del HEAD exacto**.
No se publicó en registry, no se descargó a la VPS y no se cargó.

## 8. Estado por módulo

| Módulo | Estado |
|---|---|
| F3-01A/C incidencias y bandeja; F3-02A D+16; F3-02 bandeja D+20/D+30; F3-03A solicitud tardía; D03 decisión y devolución registrada; F3-04A candidatos (solo evaluación) | **Terminados y probados en CI desechable**, apagados; falta UAT |
| F3-04B productos retornados | Terminado para retornos de no recogidos, apagado; faltan retornos de cancelaciones |
| F3-04C nueva venta vinculada | Parcial: solo propuesta; venta bloqueada en la base |
| F3-01B reglas | Parcial: faltan AUD-04, 05, 06, 09, 11, 13 |
| F3-02B avisos | Implementado y bloqueado (apartado 13): sin decisión, plantilla verificada ni entrega real |
| F3-03B autorización de anulación tardía o retención | No activado |
| F3-05 cierre | Pendiente |

## 9. Qué bloquea el 100 %

1. **Autorizaciones no definidas:** quién autoriza una retención, la anulación tardía y la venta de un producto recuperado; D11–D15.
2. **Cobranza:** correspondencia con un rol y pantalla para conceder el permiso (hoy solo por la función de base de datos).
3. **Separación de funciones:** la misma persona puede decidir y registrar una devolución.
4. **Plazos y campos:** D09 (AUD-05/06/09), D10 (AUD-04), «pago incierto» (AUD-11) e «incongruente o duplicado» (AUD-13).
5. **Avisos y fuentes:** D08, D16, plantillas aprobadas en Meta; confirmación de Shalom sobre sus fechas; D17.
6. **QA aislado** fuera de este servidor para UAT con roles reales.
7. **Recuperación:** se exige respaldo y restauración probados y se pidió no crear respaldos. Sin mecanismo aprobado, **NO-GO**.
8. **Etiqueta D+20:** conviven «En abandono» (Shalom) y «En evaluación de oferta» (bandeja).
9. **PDF v0.2** no disponible: el cumplimiento se mide contra la matriz del repositorio.

Límites conocidos: la reserva dura entre 1 y 168 horas (límite técnico, no regla de negocio); Cobranza ve las cancelaciones tardías en
Adelantos, no en su pantalla propia.

## 10. Para activar (después de un GO)

Todo está apagado por cuenta: incidencias, solicitudes tardías, candidatos, `non_pickup_case_settings.enabled`,
`order_cancellation_refund_settings.recording_enabled`, `order_advance_settings.enabled`, `non_pickup_unit_settings.enabled`.
Ninguno tiene pantalla de activación.

## 11. Actualización: configuración, simulación y ejecutor de AUD-04/05/06/09/11/13

- Migración `20270106000000` (Fase 3 pasa a 19 migraciones). Todo apagado; ninguna cuenta tiene fila de ejecutor.
- Pantalla `/logistics-audit/rules`, simulación y ruta del ejecutor sin cron programado. Detalle y coste medido en
  `LOGISTICS-DETECTION-F3-01B.md`.
- Las cinco reglas del motor anterior (AUD-01/03/07/08/14) siguen sin ejecutor ni pantalla.
- Sin verificar: tiempo máximo de consulta a través del PostgREST de producción, coste con datos reales, UAT con roles reales.
- Decisiones necesarias para activar: D09 (horas de AUD-05/06/09), D10 (AUD-04), «pago incierto» (AUD-11), señales de AUD-13, fecha de
  inicio de detección por cuenta, quién enciende el ejecutor y con qué frecuencia se programa.
- **NO-GO** se mantiene.

## 12. Actualización: cierre funcional (F3-01B, F3-03B, preparación F3-04C)

- Migraciones `20270107000000`–`20270109000000` (Fase 3 pasa a 22). Aditivas, sin filas de activación, no aplicadas en ningún entorno real.
- AUD-01/03/07/08/14: simulación y ejecutor con interruptor propio por cuenta. Sustituye la línea «sin ejecutor ni pantalla» del apartado 11.
- Cancelación tardía: observaciones y decisión registrada. Una decisión no anula, no devuelve, no retiene ni envía nada. Sin interruptor
  ni aprobadores. Con las decisiones encendidas, AUD-12 no se puede resolver sin una decisión.
- Reventa: reaparición del cliente original (bloquea reserva y propuesta), gastos registrados y libro por caso. Se corrigió que una
  propuesta pudiera guardarse después de que el cliente original recogiera o con un pago sin confirmar. La venta sigue bloqueada.
- **NO-GO** se mantiene.

## 13. Actualización: recordatorios de recojo (F3-02B)

- Migración `20270110000000` (Fase 3 pasa a 23). Aditiva, sin filas de activación, no aplicada en ningún entorno real.
- Recordatorios al cliente D+12 y D+16 de extremo a extremo con el envío bloqueado. Detalle en
  `LOGISTICS-NO-PICKUP-NOTIFICATIONS-F3-02B.md`, apartado 7.
- La integración incorpora el cambio productivo `df7feaca` (lote de Shalom).
- Sin verificar: estado de las plantillas en Meta, entrega real, coste con datos reales, UAT.
- **NO-GO** se mantiene.

## 14. Cierre técnico y veredicto (09/12/2026): **NO-GO**

- Migración `20270111000000` (Fase 3 pasa a 24): ejecución de anulación tardía aprobada, retorno de paquetes de pedidos anulados y búsqueda de
  candidatos a pedido. Aditiva para producción, todo apagado, no aplicada en ningún entorno real.
- Los dos contratos que exigían «nada identifica candidatos» pasan a exigir **un solo** llamador, accionado por una persona, sin cron.
- Línea productiva integrada en #307: `67144829` (FLOW-01, desplegada por otro trabajo durante este cierre; incluye el filtro «Pago pendiente», sin modificarlo).
- **QA integral aislado: no ejecutado.** No hay entorno utilizable: la VPS es la productiva (carga 13,6 el 09/12), `parity-qa` tiene datos reales.
- **Recuperación: no demostrada.** El respaldo de base más reciente es `pr188-predeploy-20261130T203847Z/postgres.dump` (30/11), anterior a las
  migraciones aplicadas desde entonces. Se pidió no crear respaldos. El rollback de imagen existe (contenedor anterior conservado); no cubre la base.
- **Sin verificar:** esquema productivo real frente al repositorio, variables productivas y plantillas de Meta (consultas no autorizadas).

## 15. Cierre de bloqueos técnicos (09/12/2026): sigue **NO-GO**

- `20270112000000` (Fase 3 pasa a 25 migraciones): inventario, reserva y propuesta por pieza, apagado.
- Check de FLOW-01: su comparación para ramas sin migraciones se omite solo en la rama de integración, que ejecuta la equivalente.
- Decisiones: `F3-DECISIONS-STATUS-20261209.md`. QA aislado: `F3-ISOLATED-QA-PLAN.md` (no ejecutado).
- Recuperación: el dueño prohibió crear respaldos (09/12/2026); el ensayo con volcados se retiró. Ver `F3-DEPLOY-RUNBOOK.md` §7–8 en la rama de integración. Sigue **NO-GO**.
