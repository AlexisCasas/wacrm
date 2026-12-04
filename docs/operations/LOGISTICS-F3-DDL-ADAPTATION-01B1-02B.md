# F3-01B.1 y F3-02B — adaptación de DDL (evidencia de la sonda, sin implementar)

Sonda: ejecución GitHub Actions 47365111125, commit 29a05acc, rama `qa/f3-ddl-probe-20261204` (desechable, nunca se fusiona). Postgres 17 de servicio + Supabase CLI 2.113.0 (PG 17.6.1.158). Solo datos sintéticos.

| Prueba | Resultado observado |
|---|---|
| `psql -1 -f` con `CREATE INDEX CONCURRENTLY` | ERROR: cannot run inside a transaction block (exit 3) |
| `psql -f` (autocommit), 1 y 2 sentencias | OK (exit 0) |
| `psql -c "<varias sentencias>"` (transacción implícita) | ERROR (exit 1) |
| `ALTER TABLE … ADD CONSTRAINT … NOT VALID` / `VALIDATE CONSTRAINT` | OK; `convalidated=t` tras validar |
| drop + add NOT VALID + validate en UNA transacción | OK, pero el bloqueo de DROP/ADD (ACCESS EXCLUSIVE) se retiene hasta el commit: no reduce el bloqueo |
| `supabase db reset` con migración `CREATE TABLE; CREATE INDEX CONCURRENTLY` | OK (exit 0) |

## Interpretación
1. El ejecutor de CI (Supabase CLI) acepta CONCURRENTLY; `psql -1` no. Los pasos de `migrations.yml` que re-aplican cada migración con `-1` (idempotencia) fallarían con una migración con CONCURRENTLY. Hay que re-aplicarla sin `-1`.
2. El procedimiento real de producción (psql con o sin `-1`) NO está probado aquí: debe decidirse y documentarse antes de usar CONCURRENTLY.
3. `IF NOT EXISTS` omite un índice INVALID dejado por un CONCURRENTLY interrumpido: requiere verificación previa/posterior `pg_index.indisvalid`.

## Propuesta F3-01B.1 (5 índices parciales en tablas operativas)
Migración propia, solo los 5 `CREATE INDEX CONCURRENTLY IF NOT EXISTS`, sin transacción, un paso por índice; chequeo posterior de `indisvalid` y de que el índice se use (EXPLAIN con datos sintéticos). Mientras la tabla sea pequeña el bloqueo es breve, pero el tamaño en producción NO está medido (requiere consulta de solo lectura autorizada).

## Propuesta F3-02B (notifications)
Migración A: DROP de las dos constraints y ADD con `NOT VALID` (bloqueo breve, sin escaneo). Migración B (transacción separada): `VALIDATE CONSTRAINT` (no bloquea escrituras). Los valores existentes son un subconjunto (`conversation_assigned`, `shipment_destination_alert`), por lo que la validación no debe fallar; se prueba en CI con filas sintéticas de ambos tipos.

Pendiente de aprobación antes de implementar. D03/D04/D05 no tocadas.
