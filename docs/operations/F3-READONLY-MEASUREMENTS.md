# Fase 3 · Mediciones de solo lectura previas a cualquier aplicación en producción

**Estado: preparadas y validadas en CI desechable. No se han ejecutado en producción y no se ejecutan sin autorización específica y escrita.**

Archivo: `supabase/ops/f3-readonly-measurements.sql`.

## 1. Garantías del archivo

- Una sola transacción `READ ONLY` que termina siempre en `ROLLBACK`; si algo intentara escribir, PostgreSQL lo rechaza.
- `statement_timeout = 30s`, `lock_timeout = 2s`, `idle_in_transaction_session_timeout = 60s` (con `SET LOCAL`: solo dentro de la transacción).
- `EXPLAIN` **sin `ANALYZE`** (con `ANALYZE` se ejecutaría la sentencia): solo estimaciones.
- Las filas de tablas grandes salen de estadísticas del planificador (`reltuples`), no de `count(*)`. Los conteos que sí escanean son de predicados acotados (sección 3, 4 y 5) y los cubre el timeout.
- No lee texto de mensajes, datos de clientes ni de pagos. La sección de actividad **no** lee `query` de otras sesiones.
- Un test de contrato (`src/lib/orders/ops/f3-readonly-sql.test.ts`) falla si el archivo contiene cualquier palabra de escritura, DDL, `ANALYZE` o `COPY`, si no empieza con `BEGIN READ ONLY` o no termina con `ROLLBACK`. El paso de CI lo ejecuta sobre una base desechable con las migraciones aplicadas, para comprobar que las columnas y tablas que consulta existen.

## 2. Cómo ejecutarlo (solo con autorización)

Preferir una **réplica de lectura o un backup restaurado**; fuera de hora punta; una sola vez; guardar la salida.

```bash
psql "$DB_URL" -X -v ON_ERROR_STOP=1 -f supabase/ops/f3-readonly-measurements.sql | tee f3-measurements.txt
```

No ejecutar la suite de tests ni bases temporales en el servidor de producción (incidente del 2026-11-28).

## 3. Qué responde cada sección y cómo leerla

| Sección | Pregunta | Cómo decidir |
|---|---|---|
| 1 | Tamaño, filas estimadas, filas muertas, último autovacuum de las tablas afectadas | Tablas grandes: planificar ventana para índices y `VALIDATE`; muchas filas muertas: revisar autovacuum antes |
| 2 / 2b | ¿Estado de los 5 índices? ¿Hay algún índice `INVALID` en `public`? | Cualquier `INVALID` se resuelve antes (ver `F3-CONCURRENT-INDEXES-PROCEDURE.md` §5) |
| 3 / 3b | Filas que cumplen cada predicado y plan estimado hoy | Pocas filas = índices pequeños y construcción corta. Tras crear los índices se espera un plan de índice |
| 4 | Volumen de `notifications`, tipos existentes, filas que **rechazarían** las dos constraints nuevas | `rows_refused_*` debe ser **0**; si no, `VALIDATE` falla y deja la constraint `NOT VALID` hasta corregir esas filas (decisión aparte, no se borran por defecto) |
| 4b | Constraints actuales de `notifications` y si están validadas | Saber qué reemplaza `DROP/ADD` y que el `DROP` + `ADD ... NOT VALID` solo toma un bloqueo breve |
| 5 / 5b | Cuántas filas vería el backfill de `order_shipment_arrivals`, por fuente y por forma del texto de fecha; cuántos envíos están en destino; escrituras acumuladas sobre `order_shipments` | El backfill es un único `INSERT ... SELECT` sobre `order_shipments`: el número de la sección 5 es su tamaño. Las filas con forma `other_unrecognised` quedan con fecha no reconocida (nunca elegibles), no fallan: `shalom_arrival_basis` captura `data_exception` |
| 6 | Transacciones de más de 1 minuto, transacciones preparadas, bloqueos sobre las tablas | Una transacción larga retrasa el final de `CREATE INDEX CONCURRENTLY` y de `VALIDATE`; resolver o esperar antes |
| 7 | Parámetros que cambian la duración, si es réplica, tamaño de la base | `maintenance_work_mem` bajo alarga la construcción de índices |

Nota: `estimated_rows = -1` significa que PostgreSQL aún no ha analizado esa tabla (sin estadísticas); no es un error. Se interpreta con `n_live_tup` y con el tamaño en disco.

## 4. Riesgos que NO se pueden medir aquí

- Tiempo real de bloqueo: la parte breve de `DROP/ADD CONSTRAINT ... NOT VALID` de `notifications` toma `ACCESS EXCLUSIVE` un instante; si hay una transacción larga sobre `notifications`, esa sentencia espera y las demás sesiones esperan detrás. Mitigación: ejecutar con `SET lock_timeout = '3s'` y reintentar (la migración es idempotente); la sección 6 muestra si hay candidatos a bloquearla.
- Efecto del trigger sobre la latencia de Shalom: ver `F3-SHALOM-TRIGGER-IMPACT-MEASUREMENT.md`.
- Planes con datos reales tras crear los índices: se miran con `EXPLAIN` (sin `ANALYZE`) después de aplicar.

## 5. Revisión de planes y riesgos de las propias consultas

- Secciones 3, 4 y 5 hacen escaneos secuenciales de tablas que no deberían ser gigantes; el `statement_timeout` de 30 s los acota y devuelve error en lugar de cargar el servidor. Si una tabla supera ese tiempo, el error mismo es el dato (tabla grande): repetir sobre réplica con un timeout mayor y autorización.
- La sección 6 consulta `pg_stat_activity` y `pg_locks`: son vistas en memoria, ligeras.
- Nada usa `FOR UPDATE`, `LOCK`, `pg_sleep` ni funciones del esquema de la aplicación (así funciona también antes de aplicar las migraciones, salvo las tablas de F3 que se consultan solo si existen).
