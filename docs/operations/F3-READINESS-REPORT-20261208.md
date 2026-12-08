# Fase 3 — informe de preparación para QA integral (08/12/2026, segunda ronda)

**Veredicto: NO-GO para desplegar o declarar la Fase 3 completa.** CI en verde no autoriza despliegue. No se modificó la base ni el
contenedor productivo, no se fusionó nada, no se creó ningún respaldo y no se envió ningún mensaje.

El PDF `WACRM_Fase_3_Propuesta_Funcional` (v0.2) **no estaba disponible** y no se leyó; los audios del 05/12 tampoco se escucharon. Se usó la
matriz del repositorio y el texto documentado de D-NR-01..04.

## 1. Código y CI (ambos PR en borrador)

| Rama / PR | Base | SHA de código validado | Resultado |
|---|---|---|---|
| `planning/f3-full-scope-20261205` · #279 | (sin cambio) | `c2c5c186` | 11 PASS, 1 omitido, 0 fallos |
| `integ/f3-prod-line-20261208` · #307 | `integ/olva-final-20261207` (`ffaa1379`) | `be10dec3` | 16 PASS, 1 omitido, 0 fallos |

El omitido es el job que solo corre cuando `CI` falla. Los commits posteriores a esos SHA solo cambian documentos.

**Producción avanzó el 08/12 a las 02:20Z** (otra sesión, con su autorización): `wacrm-app:olva-manual-ffaa1379e9c2`, con las migraciones
`20261231000001` y `20261231000000`. #307 incorpora esa línea.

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

`supabase/ci/f3-prod-line-order-probe.sh` (solo GitHub Actions) reconstruye producción con 19 archivos posteriores a la línea Olva, cada uno
con el checksum registrado al aplicarse.

| Comprobación | Resultado |
|---|---|
| Las 15 migraciones F3 aplican encima | Sí; **`20261210000001` requiere `supabase_admin`** |
| Objetos productivos | 4060; 0 eliminados, 8 cambiados (7 funciones con guardas de pedido anulado y `notifications_type_check`) |
| Orden producción→F3 frente a F3→producción | Esquema idéntico |
| Pendiente de #305 antes o después de F3 | Esquema idéntico |
| 15 suites F3 y 7 de la línea productiva | PASS (5 suites F3 como dueño de la tabla, porque desactivan un trigger) |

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

Construida en un runner de GitHub desde #307, con la huella de configuración pública igual a la productiva, arranque sin red verificado y
artefacto con `SHA256SUMS` (7 días). Para `be10dec3`: ejecución `47973489721`, artefacto `f3-candidate-be10dec3…`. Cada commit nuevo genera
otro artefacto; **solo vale el del HEAD exacto**. No se publicó en registry, no se descargó a la VPS y no se cargó.

## 8. Estado por módulo

| Módulo | Estado |
|---|---|
| F3-01A/C incidencias y bandeja; F3-02A detección D+16; F3-02 bandeja D+20/D+30; F3-03A solicitud tardía; F3-03 devolución registrada; F3-04A candidatos (solo evaluación) | **Terminados y probados en CI desechable**, apagados; falta UAT |
| F3-01B reglas | Parcial: 01, 02, 03, 07, 08, 14 (10 en F3-02A, 12 en F3-03A); faltan 04, 05, 06, 09, 11, 13 |
| F3-02B avisos | Parcial: sin plantillas verificadas ni entrega real |
| F3-03B, F3-04B, F3-04C | No activados (borradores) |
| F3-05 cierre | Pendiente |

F3-04A no tiene nada en la aplicación que identifique candidatos (por diseño, hasta que haya reglas): la pantalla queda vacía en uso real.

## 9. Qué bloquea el 100 %

1. **Plazos y campos:** D09 (AUD-05/06/09) y D10 (AUD-04).
2. **Criterios financieros y de coincidencia:** definición de «pago incierto» (AUD-11) y de «incongruente o duplicado» (AUD-13).
3. **Cancelación, recuperación y reventa:** D03, D04, D05, D11–D15 (F3-03B/04B/04C).
4. **Avisos y fuentes:** D08, D16, plantillas aprobadas en Meta; confirmación de Shalom sobre sus fechas. D17 (históricos y permisos).
5. **QA aislado** fuera de este servidor para UAT con roles reales.
6. **Recuperación:** el control exige respaldo y restauración probados y se pidió no crear respaldos. Sin mecanismo aprobado, **NO-GO**.
7. **Etiqueta D+20:** conviven «En abandono» (Shalom) y «En evaluación de oferta» (bandeja); decidir antes de capacitar.

## 10. Para activar (después de un GO)

Cada módulo está apagado por cuenta (incidencias, solicitudes tardías, candidatos, `non_pickup_case_settings.enabled`,
`order_cancellation_refund_settings.recording_enabled`). Ninguno tiene pantalla de activación.
