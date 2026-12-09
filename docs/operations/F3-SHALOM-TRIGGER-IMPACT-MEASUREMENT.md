# F3-02A · Cómo medir el impacto del trigger de Shalom sin escribir ni interferir

**Estado: método preparado; la medición sintética corre en CI desechable. En producción no se mide escribiendo: no se crea, actualiza ni borra nada.**

## 1. Qué hace el trigger (de la migración, para razonar el coste)

`order_shipments_capture_arrival` es `AFTER INSERT OR UPDATE OF logistic_status, destination_entered_at` sobre `order_shipments`, por fila, `SECURITY DEFINER`.

- Se dispara en cada `INSERT` y en cada `UPDATE` que **nombre** `logistic_status` o `destination_entered_at` en su `SET`, aunque el valor no cambie. Un `UPDATE` que solo toque otras columnas (el resultado habitual del sondeo: `last_success_at`, `last_raw`, contadores) **no lo dispara**.
- Si la fila no está `at_destination` con `destination_entered_at`, la función no hace nada más.
- Si lo está: un `INSERT ... ON CONFLICT DO NOTHING` en `order_shipment_arrivals` dentro de un bloque con `EXCEPTION` (una subtransacción). Si la llegada ya existe, es una búsqueda por la clave única y no inserta.
- Solo ante `data_exception` o `integrity_constraint_violation` registra el fallo en `order_shipment_arrival_capture_failures` y emite un `WARNING`; el resto de errores se propaga (la escritura de Shalom falla como antes).
- Una subtransacción por fila en las filas en destino tiene coste y, con muchas subtransacciones abiertas en una misma transacción (más de 64), puede forzar el uso de `pg_subtrans`. Por eso el sondeo debe seguir actualizando fila a fila (un envío por transacción) y no en lotes enormes.

## 2. Medición sintética, en CI (hecha)

`supabase/ci/shalom-capture-trigger-impact.sh` crea una cuenta y filas **sintéticas** en la base desechable de GitHub Actions y compara las **mismas sentencias** con el trigger desactivado y activado:

| Fase | Qué mide |
|---|---|
| `insert_at_destination` | alta de envíos que ya llegan a destino (el trigger inserta una llegada por fila) |
| `update_listened_column_arrival_exists` | `UPDATE` que nombra `destination_entered_at` con la llegada ya registrada (camino `ON CONFLICT DO NOTHING`) |
| `update_other_column` | `UPDATE` de una columna que el trigger no escucha (control: debe ser ≈ 1) |

Imprime medianas en ms y µs por fila y la razón activado/desactivado. **No tiene umbral**: un límite de velocidad en un runner compartido sería una prueba inestable. Falla solo si el fixture o la semántica se rompen (número de llegadas, fallos registrados). Los números de cada corrida quedan en el log del paso de CI y se citan en el PR. Son una **cota comparativa**, no una predicción de producción: hardware y datos distintos.

No se ejecuta nunca fuera de una base local desechable (el script rechaza cualquier URL que no sea `postgresql://postgres:*@127.0.0.1:*/*`).

## 3. En producción: solo observación pasiva (con autorización de lectura)

Sin generar escrituras ni tocar el trigger:

1. **Volumen de escrituras que lo disparan**: sección 5b de `supabase/ops/f3-readonly-measurements.sql` (inserciones y actualizaciones acumuladas sobre `order_shipments`, y cuántos envíos están en destino).
2. **Latencia de la función, tras aplicar F3-02A y solo en una ventana autorizada**: con `track_functions = 'pl'` (parámetro del servidor, sin escribir datos) la vista `pg_stat_user_functions` informa `calls` y `total_time` de `order_shipments_capture_arrival`: tiempo medio = `total_time / calls`. Activar ese parámetro es un cambio de configuración: se pide autorización aparte y se vuelve a su valor anterior.
3. **Fallos capturados**: `SELECT count(*), max(created_at) FROM order_shipment_arrival_capture_failures` (lectura). Cada fila es un envío cuya llegada no se registró; `repair_arrival_captures` las repara (solo `service_role`, idempotente) y no forma parte de la medición.
4. **Advertencias**: contar en el log del servidor `order_shipments_capture_arrival: arrival not captured` (lectura de logs, sin guía completa: el mensaje enmascara el número).
5. **Latencia end-to-end del sondeo de Shalom**: la que ya registra la aplicación; comparar antes y después de aplicar con la misma ventana horaria.

No hacer: crear pedidos o envíos de prueba en producción, desactivar el trigger (`ALTER TABLE ... DISABLE TRIGGER`), ejecutar `EXPLAIN ANALYZE` sobre `UPDATE`/`INSERT`, ni correr el script de la sección 2.

## 4. Cómo leer el resultado

- `update_other_column` ≈ 1,0 confirma que el trigger no estorba al sondeo habitual.
- `update_listened_column_arrival_exists` y `insert_at_destination` dan el sobrecoste por escritura que **sí** dispara el trigger; multiplicarlo por la tasa de la sección 3.1 da un orden de magnitud del coste agregado.
- Si en producción (3.2) el tiempo medio por llamada fuera del mismo orden que el sintético, el riesgo es bajo; si lo superase por mucho, parar y analizar antes de activar F3-02A en más cuentas.

## 5. No medido

Latencia real en producción, tamaño de `order_shipments` y tasa de escrituras: dependen de la autorización de lectura de la sección 3. Hasta entonces solo existe la cota sintética de CI.
