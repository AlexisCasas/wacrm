# F3-01B.1 · Procedimiento para aplicar `20261210000001` (índices `CREATE INDEX CONCURRENTLY`)

**Estado: documento de preparación. No se ejecuta en producción sin autorización específica y escrita.** Nada de lo de abajo se ha ejecutado en producción.

## 1. Qué es el archivo y por qué es distinto

`supabase/migrations/20261210000001_logistics_detection_indexes.sql` crea cinco índices parciales (uno por sentencia, nada más en el archivo):

| Índice | Tabla | Predicado |
|---|---|---|
| `order_documents_detect_ocr_failed_idx` | `order_documents` | `kind='voucher' AND status='pending_review' AND ocr_status='failed'` |
| `order_template_dispatches_detect_failed_idx` | `order_template_dispatches` | `status='failed'` |
| `order_customer_template_dispatches_detect_failed_idx` | `order_customer_template_dispatches` | `status='failed'` |
| `order_shipment_voucher_messages_detect_failed_idx` | `order_shipment_voucher_messages` | `status='failed'` |
| `order_shipment_messages_detect_failed_idx` | `order_shipment_messages` | `status='failed' AND next_attempt_at IS NULL` |

`CREATE INDEX CONCURRENTLY` **no puede ejecutarse dentro de una transacción**. Aplicado con `psql -1` / `--single-transaction` falla con `25001` (verificado en CI: el paso lo comprueba a propósito). Con `psql` en autocommit y con `supabase db reset` del CLI 2.113.0 funciona (CI, run 47365111125 y posteriores). No usa bloqueo que impida lecturas ni escrituras; sí espera a las transacciones que ya estaban abiertas al empezar.

Las funciones endurecidas están en otro archivo, `20261210000000`, que **no** crea índices y es transaccional. Aplicar primero ese y después este.

## 2. Antes de empezar (todo de solo lectura)

1. Ejecutar `supabase/ops/f3-readonly-measurements.sql` **solo con autorización**, idealmente contra una réplica o un backup restaurado, fuera de hora punta. Mirar secciones 1, 2, 2b, 3 y 6:
   - Tamaño y filas estimadas de las cinco tablas (sección 1) y cuántas filas cumplen cada predicado (sección 3): pocas filas implican índices pequeños y construcción corta.
   - Ningún índice `INVALID` previo en `public` (2b). Si hay alguno, resolver primero (sección 5).
   - Sin transacciones largas ni preparadas (sección 6): `CONCURRENTLY` espera a que terminen las que empezaron antes; una transacción de horas bloquea el final del trabajo (no las escrituras).
2. Espacio en disco: cada índice parcial ocupa una fracción de la tabla; confirmar holgura de al menos el tamaño de la tabla más grande en el volumen de datos (fuera de SQL).
3. Backup/punto de restauración reciente y verificado; ventana acordada; persona que puede abortar.
4. Confirmar que el archivo aplicado es el del manifest: `sha256sum supabase/migrations/20261210000001_logistics_detection_indexes.sql` igual al `sha256` de su entrada en `supabase/release/migration-manifest.json`.

## 3. Aplicación

Un solo método, sin `-1`, sin `--single-transaction`, con timeouts propios de la sesión (no afectan a nadie más):

```bash
PGOPTIONS='-c lock_timeout=5s -c statement_timeout=0 -c idle_in_transaction_session_timeout=60s' \
  psql "$DB_URL" -X -v ON_ERROR_STOP=1 -f supabase/migrations/20261210000001_logistics_detection_indexes.sql
```

- `lock_timeout=5s`: la fase breve que toma un bloqueo corto no puede quedarse esperando por detrás de otra sesión y bloquear a las demás; si falla por esto se reintenta (es idempotente, ver 5).
- `statement_timeout=0`: la construcción puede tardar; el límite lo pone la persona que vigila, no el servidor.
- Si se usa el CLI (`supabase db push`), registrar que ejecuta el archivo sentencia por sentencia; el resultado se verifica igual con la sección 4.
- Observar durante la construcción (solo lectura): `SELECT pid, phase, blocks_done, blocks_total FROM pg_stat_progress_create_index;` y la lista de la sección 6 del archivo de mediciones.

## 4. Verificación obligatoria (`indisvalid`)

```bash
psql "$DB_URL" -X -v ON_ERROR_STOP=1 -f supabase/ci/logistics-detection-indexes-check.sql
```

Debe terminar con `LOGISTICS_DETECTION_INDEXES=PASS`. Falla (`INVALID_OR_MISSING_INDEX` o `INVALID_INDEX_IN_PUBLIC`) si alguno de los cinco falta, tiene `indisvalid = false` o `indisready = false`, o si hay cualquier índice inválido en `public`. Equivalente manual:

```sql
SELECT c.relname, i.indisvalid, i.indisready
  FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid
 WHERE c.relnamespace = 'public'::regnamespace AND c.relname LIKE '%detect%idx';
```

Sin `PASS` no se registra la migración como aplicada ni se continúa con otras.

## 5. Recuperación si un índice queda `INVALID`

Una construcción interrumpida (cancelación, `lock_timeout`, caída de conexión, deadlock) deja el índice **`INVALID`** y `IF NOT EXISTS` lo **saltaría**: por eso la verificación de la sección 4 es obligatoria.

1. Identificar los inválidos con la consulta de arriba (o 2b del archivo de mediciones).
2. Para cada uno, por separado y sin transacción:
   ```sql
   DROP INDEX CONCURRENTLY IF EXISTS public.<nombre_del_indice_inválido>;
   ```
3. Volver a ejecutar el archivo completo de la sección 3: los índices válidos se saltan, el borrado se recrea.
4. Repetir la verificación de la sección 4.

Causas a descartar antes de reintentar: transacción larga que impide terminar (sección 6 de las mediciones), `lock_timeout` demasiado corto, disco lleno.

## 6. Reversión segura

Los índices solo aceleran lecturas del detector; quitarlos no cambia datos, reglas ni resultados (solo vuelve la lectura lenta).

```sql
-- una sentencia por índice, sin transacción
DROP INDEX CONCURRENTLY IF EXISTS public.order_documents_detect_ocr_failed_idx;
DROP INDEX CONCURRENTLY IF EXISTS public.order_template_dispatches_detect_failed_idx;
DROP INDEX CONCURRENTLY IF EXISTS public.order_customer_template_dispatches_detect_failed_idx;
DROP INDEX CONCURRENTLY IF EXISTS public.order_shipment_voucher_messages_detect_failed_idx;
DROP INDEX CONCURRENTLY IF EXISTS public.order_shipment_messages_detect_failed_idx;
```

No se revierte el archivo de funciones (`20261210000000`) por esta vía: es independiente, transaccional y su reversión es una decisión aparte con su propio kit.

## 7. Qué NO está medido

Tamaño real de las cinco tablas en producción, número de filas que cumplen cada predicado, duración de la construcción y presencia de transacciones largas. Son las secciones 1, 3 y 6 del archivo de mediciones; requieren autorización de lectura específica.
