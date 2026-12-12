# Pago pendiente 24 h — activación controlada (preparada, NO ejecutada)

Decisión del usuario: la etiqueta se activa **solo** al enviarse correctamente las instrucciones de pago del Flow
«Pregunta - Métodos de pago 2.0». Ningún otro Flow ni nodo.

## Flow y nodos verificados (auditoría de solo lectura, 2026-12-04)

Flow `0ccac5ae-8f7b-4ebb-9f60-e77f296533c9`, activo, disparador `keyword`, cuenta de producción.
Cada nodo es `send_message` con el mismo texto (281 caracteres): datos a rellenar + «Adelanto de S/ N» + Plin/Yape.

| Adelanto | node_key | node id | md5(config) previo | siguiente nodo |
|---|---|---|---|---|
| S/ 20 | send_message_12 | 0d7e725b-ed50-46d7-9244-f4a97fdbb872 | b8426cf2e22fcb79c6dcf99e4d23f83e | set_contact_field_4 |
| S/ 30 | send_message_8  | e22eef5a-4619-4a27-911b-273695e6c479 | 27614592735bcd602a0e16190b3dd91d | set_contact_field_3 |
| S/ 40 | send_message_5  | a34cc414-b92f-402a-b299-dc040fe1b4d5 | 0b9fa653cfd1b9c60221b40f875ee1b8 | set_contact_field_2 |
| S/ 50 | send_message_2  | a9d87fa0-e601-4072-9e64-e921bfba16d4 | 115b950026898a826dbb4033227c16c0 | set_contact_field |

No marcados (no envían métodos de pago): `send_message`, `_4`, `_7`, `_10` («Estos son los datos…»), `_3/_6/_9/_11`
(«Nos envía su comprobante…»), `_13` («Muchas gracias…»), `_14` («Nos envía sus datos…»), `_15` («Nos confirma su pedido…»).
Ningún otro Flow contiene texto «Adelanto de S/». Hoy 0 nodos tienen `mark_payment_pending_24h`.

## Procedimiento mínimo (requiere autorización posterior, DESPUÉS del despliegue y de la migración 20261223000001)

Una sola transacción; falla (0 filas) si el nodo cambió desde la auditoría; solo añade la clave, no toca texto ni conexiones:

```sql
BEGIN;
SET LOCAL lock_timeout = '3s'; SET LOCAL statement_timeout = '15s';
WITH t(id, md5) AS (VALUES
  ('0d7e725b-ed50-46d7-9244-f4a97fdbb872'::uuid,'b8426cf2e22fcb79c6dcf99e4d23f83e'),
  ('e22eef5a-4619-4a27-911b-273695e6c479','27614592735bcd602a0e16190b3dd91d'),
  ('a34cc414-b92f-402a-b299-dc040fe1b4d5','0b9fa653cfd1b9c60221b40f875ee1b8'),
  ('a9d87fa0-e601-4072-9e64-e921bfba16d4','115b950026898a826dbb4033227c16c0'))
UPDATE flow_nodes n SET config = n.config || '{"mark_payment_pending_24h": true}'::jsonb
FROM t WHERE n.id = t.id AND n.flow_id = '0ccac5ae-8f7b-4ebb-9f60-e77f296533c9' AND md5(n.config::text) = t.md5;
-- esperado: UPDATE 4. Si no, ROLLBACK.
COMMIT;
```

Reversión: `UPDATE flow_nodes SET config = config - 'mark_payment_pending_24h' WHERE id IN (…los 4 ids…)`.
La etiqueta ya creada caduca sola a las 24 h; no se borra ninguna fila de forma automática.
