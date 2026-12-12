# F3-02A — captura de llegadas aislada: límites transaccionales (implementado en QA, no aplicado)

Implementa el diseño de #248. Migración: `20261211000000_shalom_no_pickup_detection.sql` (adaptada). Pruebas: `supabase/ci/shalom-arrival-capture-isolation-test.sql` (T1–T8, T10, T11) y `supabase/ci/shalom-arrival-capture-concurrency.sh` (T9).

## Qué ocurre ante un error del INSERT de la llegada
| Error | Comportamiento | Evidencia |
|---|---|---|
| Clase 22 (data_exception) o 23 (integridad) | La escritura de Shalom continúa; solo el INSERT de la llegada se revierte (sub-transacción PL/pgSQL). | Fila en `order_shipment_arrival_capture_failures` (SQLSTATE, mensaje ≤300, guía enmascarada, texto de fecha ≤40) + `RAISE WARNING`. |
| Cualquier otra (55P03, 40001, 40P01, 57xxx, 53xxx, XX…) | Se propaga: se revierte TODA la escritura de Shalom, igual que antes de este cambio. | Ninguna fila; el poller reintenta como siempre. |
| El registro del fallo también falla | Se propaga (falla cerrada): se revierte todo. | Ninguna; nunca hay pérdida silenciosa. |

## Límites (honestos)
1. El registro del fallo y la escritura de Shalom confirman o se revierten juntos: si la transacción externa se revierte por otra causa, el registro desaparece con ella (y Shalom reintentará).
2. La sub-transacción añade un savepoint solo cuando `logistic_status = 'at_destination'`; el costo no está medido.
3. `order_shipment_arrival_capture_failures` es un registro, no una cola: no se marca como reparado; "pendiente" = envío con `destination_entered_at` sin fila en `order_shipment_arrivals`.
4. `repair_arrival_captures` solo crea llegadas que faltan (`ON CONFLICT DO NOTHING`), con el mismo criterio de fecha que el trigger; la fecha se deduce de `last_raw` MÁS RECIENTE del envío, que puede diferir de la respuesta original (queda como `unrecognized` si no concuerda).
5. El backfill de la migración corre en una sola transacción; su tamaño en producción NO está medido.
6. Nada de esto activa detección, notificaciones ni mensajes. D03/D04/D05 no se tocan.
