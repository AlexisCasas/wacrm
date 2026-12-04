# F3-02A — aislamiento del fallo de captura de llegadas (DISEÑO, sin implementar)

Estado: borrador para revisión. Nada de esto está aplicado ni implementado. Fuente auditada: `20261211000000_shalom_no_pickup_detection.sql` (línea #221, sha256 en manifest).

## Problema
`order_shipments_capture_arrival` (AFTER INSERT/UPDATE OF logistic_status, destination_entered_at) corre dentro de la transacción que aplica la respuesta de Shalom, también con el detector apagado. Un error (FK, CHECK, bloqueo, disco) revierte la escritura de seguimiento de Shalom. `shalom_arrival_basis` ya captura `data_exception`; el INSERT no tiene protección.

## Propuesta
1. Bloque interno `BEGIN … EXCEPTION WHEN <lista cerrada> THEN …` = subtransacción: solo el INSERT de la llegada se revierte, la escritura de Shalom continúa.
2. Capturar SOLO clase 22 (data_exception) y clase 23 (integrity_constraint_violation). NO capturar: 40001/40P01 (serialización/deadlock), 55P03 (lock_not_available), 57xxx (cancelación, timeout, apagado), 53xxx (recursos), XX. Esos se propagan como hoy.
3. En el handler, insertar en `order_shipment_arrival_capture_failures` (sin FK ni CHECK restrictivos; account_id, order_id, identifier_version, destination_episode, entered_at, entered_source, last_raw destino_fecha (≤40), sqlstate, message, created_at). Se inserta en la transacción externa: queda confirmada junto con la escritura de Shalom.
4. Si ese INSERT de evidencia también falla: se re-lanza el error (falla cerrada). Nunca se pierde evidencia en silencio.
5. `RAISE WARNING` con sqlstate y order_id (sin guía completa; usar guide_masked).
6. Reparación: función service-role `repair_arrival_captures(p_account, p_limit)` que reintenta desde `order_shipments` (que conserva destination_entered_at y last_raw) con `ON CONFLICT DO NOTHING`; idempotente. Mientras no exista llegada, la evaluación ya devuelve no-elegible (nunca se notifica por inferencia).

## Garantías transaccionales
- Atomicidad: arrival + shipment, o shipment + fila de fallo; nunca shipment sin una de las dos (salvo errores no capturados, que abortan todo como hoy).
- Sin pérdida: la fila de fallo y la propia fila de order_shipments conservan los datos para reparar.
- Sin cambio en el flujo Shalom para los casos felices: misma lógica; costo de subtransacción solo cuando logistic_status = 'at_destination'.
- Sin efectos de negocio: no mensajes, no estados de pedido.

## Casos de prueba requeridos (CI desechable)
T1 camino feliz: una llegada, trigger no escribe fallos. T2 idempotencia: repetir UPDATE no duplica. T3 violación de CHECK forzada (fixture con función de captura que lanza 23514): Shalom se confirma, 1 fila de fallo, 0 llegadas. T4 FK (23503) idem. T5 fallo del propio registro de fallos: toda la transacción aborta. T6 error NO listado (55P03, 40001 simulado con RAISE USING ERRCODE): se propaga, nada se guarda. T7 reparación: tras T3, `repair_arrival_captures` crea la llegada una vez, segunda ejecución no cambia nada. T8 aislamiento de cuenta y roles (fallos legibles solo con order_shipments_access). T9 carrera: dos actualizaciones concurrentes del mismo envío. T10 detector apagado: igual comportamiento. T11 backfill de la migración idempotente (2 aplicaciones).

## Fuera de alcance / pendiente
Tamaño del backfill en producción (no medido; requiere autorización y consulta de solo lectura). D03/D04/D05 no tocadas.
