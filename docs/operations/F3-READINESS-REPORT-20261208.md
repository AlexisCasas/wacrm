# Fase 3 — informe de preparación para QA integral (08/12/2026)

**Veredicto: NO-GO para desplegar o declarar la Fase 3 completa. Los dos PR quedan listos para QA integral.** CI en verde no autoriza
despliegue. No se tocó la base ni el contenedor productivo, no se fusionó nada, no se creó ningún respaldo y no se envió ningún mensaje.

El PDF `WACRM_Fase_3_Propuesta_Funcional` (v0.2) **no estaba disponible** y no se leyó; los audios del 05/12 tampoco se escucharon. Se usó la
matriz del repositorio y el texto documentado de D-NR-01..04.

## 1. Código y CI (ambos PR siguen en borrador)

| Rama / PR | SHA de código validado | Resultado |
|---|---|---|
| `planning/f3-full-scope-20261205` · #279 | `8e54070f` | 11 PASS, 0 fallos |
| `integ/f3-prod-line-20261208` · #307 (sobre `6b31dc92`) | `3805f0ba` | 13 PASS, 2 guardas antiguas en rojo |

Los commits posteriores a esos SHA solo cambian documentos.

En #307 siguen en rojo, **sin ejecutar su suite** y sin haberlas modificado:
- `Migration order alternatives…`: exige que producción sea la del 04/12 (`759305fb`). La sustituye, para la línea actual, la sonda de §3.
- `qa` (SHALOM-FIX-01): exige que un PR contra esa base no toque código de la aplicación.

## 2. Lo nuevo de esta ronda

- **Navegador** (`scripts/qa/f3-browser`, 6 casos, datos sintéticos): enlace desde Confirmados, D+19 fuera, apertura, derivación, retorno con
  evidencia, resolución, reapertura solo por Supervisor, historial completo, Comercial y otra cuenta sin acceso; devolución parcial, duplicada,
  excesiva, comprobante, anulación, Logística solo lectura y módulos apagados.
- **Enlace desde Confirmados** «Seguimiento D+20 / D+30»: solo aparece a quien el servidor autoriza. No cambia nada más de la lista.
- **Corregido:** `logistics-incidents-test.sql` (F3-01A y AUD-02) tenía un error de sintaxis y **ningún workflow la ejecutaba**; el informe
  anterior la citaba como evidencia sin serlo. Ahora corre en CI y pasa.
- **Etiquetas y cierre administrativo** (`non-pickup-prod-line-coexistence-test.sql`): con Shalom en `abandoned` a los 20 días, la bandeja
  muestra «En evaluación de oferta» sin tocar ese estado; un pedido con cierre administrativo sigue pendiente y puede abrirse; solo
  «Solucionado» lo saca. No se añadió ninguna exclusión.

## 3. Migraciones contra la producción actual

`supabase/ci/f3-prod-line-order-probe.sh` (solo GitHub Actions) reconstruye producción: línea Olva más 17 archivos posteriores, cada uno
con el checksum registrado al aplicarse, incluidos CPU-01/02, el aislamiento de plantillas y el cierre administrativo adaptado (#297).

| Comprobación | Resultado |
|---|---|
| Las 15 migraciones F3 aplican encima | Sí; **`20261210000001` requiere `supabase_admin`** (índices sobre tablas de ese dueño) |
| Objetos productivos | 0 eliminados; 8 cambiados (7 funciones con guardas de pedido anulado y `notifications_type_check`), ninguno de los que la línea posterior tocó |
| Orden producción→F3 frente a F3→producción | Esquema idéntico |
| Pendientes de #303, #305 y #306 antes o después de F3 | Esquema idéntico |
| 14 suites F3 y 7 de la línea productiva | PASS (5 suites F3 se ejecutan como dueño de la tabla porque desactivan un trigger) |

Producción se aplica archivo por archivo, no con `supabase db push`: conservar los números es viable. La sonda no mide bloqueos ni duración
sobre datos reales; `20261210000001` usa `CONCURRENTLY` y va fuera de transacción.

**Hallazgo ajeno a F3, sin corregir:** el árbol del repositorio no reproduce producción en 10 objetos (reconciliación silenciosa de Shalom,
CPU-01 y CPU-02). No afecta a la imagen, pero una reconstrucción de la base desde el repositorio los perdería.

## 4. Fechas de Shalom sin zona horaria

Shalom envía `AAAA-MM-DD HH:MM:SS` sin zona. Producción la interpreta como hora de Perú (SHALOM-FIX-A), deducido de dos respuestas reales;
**el proveedor no lo ha confirmado**. La bandeja cuenta desde el **día escrito**, por lo que coincide con la lectura productiva actual.
- Si en realidad fuera UTC, las llegadas escritas entre 00:00 y 04:59 se contarían con un día de retraso.
- Las filas guardadas antes de SHALOM-FIX-A tienen el instante leído como UTC: en ese mismo tramo horario, el contador Shalom (por instante)
  y la bandeja (por día escrito) pueden diferir en un día.

## 5. Candidato Docker (preparado, no construido)

Ver [F3-CANDIDATE-ARTIFACT.md](F3-CANDIDATE-ARTIFACT.md) en #307. El constructor aceptaba solo una rama sin la línea productiva; ahora exige
el HEAD de la rama integrada y que contenga `6b31dc92`. Se crearon 9 variables públicas del repositorio con los valores compilados en
producción y se anotó la huella esperada. No se introdujo ningún secreto. GitHub no permite despachar el workflow mientras no esté en la rama
por defecto.

## 6. Estado por módulo

| Módulo | Estado |
|---|---|
| F3-01A/C incidencias y bandeja; F3-02A detección D+16; F3-02 bandeja D+20/D+30; F3-03A solicitud tardía; F3-03 devolución registrada; F3-04A candidatos (solo evaluación) | **Funcionalmente terminados**, apagados; falta UAT |
| F3-01B reglas | Parcial: 01, 02, 03, 07, 08, 14 (10 en F3-02A, 12 en F3-03A) |
| F3-02B avisos | Parcial: sin plantillas verificadas ni entrega real |
| F3-03B, F3-04B, F3-04C | No activados (borradores) |
| F3-05 cierre | Pendiente |

## 7. Bloqueos reales

1. **Negocio:** D03, D04, D05 y D11–D16 (F3-03B/04B/04C); D08–D10 y D16–D17 (reglas y avisos); `f3-full-scope-release-gates.json` sin aprobaciones.
2. **QA aislado:** no hay entorno para UAT (el del servidor contiene datos reales).
3. **Recuperación:** el control exige respaldo y restauración probados y se pidió no crear respaldos. Sin mecanismo aprobado, **NO-GO**.
4. **Candidato:** autorizar el registro del workflow (o aprobar otra vía de construcción).
5. **Etiqueta D+20:** conviven «En abandono» (Shalom) y «En evaluación de oferta» (bandeja) para el mismo pedido; decidir antes de capacitar.
6. **Avisos:** plantillas de Meta y evidencia de entrega; confirmación de Shalom sobre sus fechas.

## 8. Para activar (después de un GO)

Cada módulo está apagado por cuenta: `non_pickup_case_settings.enabled`, `order_cancellation_refund_settings.recording_enabled`, además de los
interruptores F3 previos. Ninguno tiene pantalla de activación.
