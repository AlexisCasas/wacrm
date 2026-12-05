# Colisión de migraciones Olva y Shalom — 05/12/2026

La operación reportó dos migraciones distintas aplicadas bajo el prefijo `20261224000000`: `manual_receipt_withdrawal` (OLVA-FIX-02) y `shalom_historical_silent_initial` (reconciliación histórica). La operación también reportó `20261224000001_manual_packaging_restart` para OLVA-FIX-02. La observación proviene del informe operativo; este PR no inspeccionó el ledger ni el esquema de la VPS.

En el árbol consolidado, Olva conserva `20261224000000` y `20261224000001`. La copia de Shalom usa `20261224000002`, con los mismos bytes y SHA-256 `adffc0cc8b749b1c4560863899a539f953f7250c400f7f5e5cde6fd768c8a43f`. Así una base vacía puede reproducir ambas funcionalidades con versiones únicas. La equivalencia está registrada en `supabase/release/migration-version-aliases.json`; es evidencia declarativa, no modifica ningún historial.

## Puerta obligatoria antes de próximas migraciones en producción

1. No ejecutar migraciones automáticas o una sincronización de ledger sobre producción únicamente porque `20261224000002` figure ausente. Su SQL incluye `ADD COLUMN` y `CREATE TRIGGER` y no debe ejecutarse otra vez si ya está aplicado.
2. Inspeccionar en solo lectura cada mecanismo real de historial o registro usado por los despliegues, nombre, hash y fecha de ambas migraciones, y verificar los objetos, funciones, triggers y permisos efectivos. Si se usa un ledger con versión como clave única, una fila `20261224000000` por sí sola no prueba que ambos SQL se aplicaron.
3. Comparar con los hashes de los tres archivos del árbol. Confirmar la equivalencia solo con evidencia de los dos contenidos y el esquema efectivo. Si falta o diverge algo, detener y preparar una corrección específica sin reejecutar los SQL originales.
4. Definir y revisar por separado un procedimiento de conciliación del ledger adecuado al mecanismo real, con verificación de efectos y autorización operativa antes de escribir. Este PR no crea marcas de migración ni cambia producción; tampoco garantiza que `supabase migration up` sepa interpretar el alias.
5. En despliegues futuros, conservar la protección de avisos históricos, el circuito y los flags Shalom y las funciones Olva. Rehacer el inventario tras comprobar el estado realmente productivo.

La migración Shalom fue aplicada inicialmente antes del despliegue Olva según los informes. El nuevo orden en una base vacía ejecuta Olva 00 y 01 antes de Shalom 02; CI debe comprobar la reconstrucción y regresiones de ambos flujos. No hay autorización implícita para aplicar ni alterar los datos productivos al fusionar este cambio.

## Auditoría de los registros

La herramienta `node scripts/release/migration-ledger.cjs audit-records <directorio-applied>` conserva todos los archivos, identifica versiones compartidas y valida el nombre completo, el hash y la procedencia del alias registrado. Es de solo lectura y falla ante evidencia ausente o ambigua. No consulta el esquema productivo, no crea archivos, no ejecuta SQL ni decide automáticamente si una migración debe aplicarse. El comando `plan` sigue limitado a las 22 migraciones históricas del bloque: no planifica patches, migraciones de agencias ni aliases. Su salida lo indica expresamente. Las cuatro migraciones cuyo registro falta necesitan su revisión independiente.
