# Pago pendiente 24 h: kit de activación (PREPARADO, NO EJECUTADO)

Nada de esto se ejecuta sin autorización expresa del dueño, **después** del despliegue de la imagen y de la migración `20261226000000`.
Datos de la auditoría de solo lectura de producción del 2026-12-05 (sin números ni credenciales; el export vive fuera del repo).

## A. Flows: qué envía realmente cada nodo (flow «Pregunta - Métodos de pago 2.0», id `0ccac5ae-8f7b-4ebb-9f60-e77f296533c9`, activo, disparador por palabra clave, 6 740 ejecuciones)
Entrada: `start → if_else_12` (el contacto aún no tiene el campo personalizado «producto/datos» = `absent`; si ya lo tiene, `end`). Las ramas `if_else_2…_15` eligen por el valor del campo de producto qué adelanto corresponde; cada rama pasa por `send_message` (4, 7, 10: «Estos son los datos que nos debe brindar por favor») y `delay` antes de llegar al nodo de adelanto.

| Nodo | Tipo | Qué envía realmente | Adelanto | Siguiente | md5(config) previo | ¿Marcar? |
|---|---|---|---|---|---|---|
| `send_message_2` | send_message | 281 caracteres: datos a rellenar + «Adelanto de S/» + Yape/cuenta | S/ 50 | `set_contact_field` → `delay_2` → `send_message_3` («Nos envía su comprobante…») | `115b950026898a826dbb4033227c16c0` | **Sí** |
| `send_message_5` | send_message | igual | S/ 40 | `set_contact_field_2` → `delay_4` → `send_message_6` | `0b9fa653cfd1b9c60221b40f875ee1b8` | **Sí** |
| `send_message_8` | send_message | igual | S/ 30 | `set_contact_field_3` → `delay_6` → `send_message_9` | `27614592735bcd602a0e16190b3dd91d` | **Sí** |
| `send_message_12` | send_message | igual | S/ 20 | `set_contact_field_4` → `delay_8` → `send_message_11` | `b8426cf2e22fcb79c6dcf99e4d23f83e` | **Sí** |
| `send_message`, `_4`, `_7`, `_10` | send_message | «Estos son los datos que nos debe brindar» (52 car.) | — | `delay…` | — | No |
| `send_message_3`, `_6`, `_9`, `_11` | send_message | «Nos envía su comprobante…» (60 car.) | — | `if_else_8…_11` | — | No |
| `send_message_13`, `_14`, `_15` | send_message | agradecimiento / pedir datos / confirmar pedido | — | `delay_9`/`end` | — | No |

Flow «PAGO O YAPE» (id `e3e047fd-3210-439f-9a62-8fbbdcd3c798`, activo, palabras clave YAPE / NUMERO DE YAPE, 825 ejecuciones): `start → send_media (imagen) → send_media_2 (imagen) → delay → send_message (409 car., «COMO AGENDAR TU PEDIDO», menciona Yape/cuenta) → delay_2 → end`.
Los datos de pago de este flow viajan en **dos imágenes** (`send_media`, `send_media_2`); el único texto es `send_message`, md5 `8aea91a1d7b0464524ae7630354aa5fa`. Hoy el motor solo honra `mark_payment_pending_24h` en `send_message`. **No se extiende el motor a `send_media`**: marcar el `send_message` final de este flow ya basta para el marcador y no requiere cambio de código. Es una **decisión del dueño** si «PAGO O YAPE» debe marcar (la instrucción de pago son las imágenes; el texto final explica cómo agendar).

Ningún otro flow activo envía instrucciones de pago. Hoy 0 nodos tienen `mark_payment_pending_24h`.

## B. SQL para los 4 nodos (una transacción; se detiene si algún nodo cambió desde la auditoría)
```sql
BEGIN;
SET LOCAL lock_timeout = '3s'; SET LOCAL statement_timeout = '15s';
CREATE TEMP TABLE _before AS
  SELECT n.id, n.node_key, md5(n.config::text) AS md5_before FROM flow_nodes n
  WHERE n.flow_id = '0ccac5ae-8f7b-4ebb-9f60-e77f296533c9' AND n.node_key IN ('send_message_2','send_message_5','send_message_8','send_message_12');
WITH t(node_key, md5) AS (VALUES
  ('send_message_2','115b950026898a826dbb4033227c16c0'), ('send_message_5','0b9fa653cfd1b9c60221b40f875ee1b8'),
  ('send_message_8','27614592735bcd602a0e16190b3dd91d'), ('send_message_12','b8426cf2e22fcb79c6dcf99e4d23f83e'))
UPDATE flow_nodes n SET config = n.config || '{"mark_payment_pending_24h": true}'::jsonb
FROM t WHERE n.flow_id = '0ccac5ae-8f7b-4ebb-9f60-e77f296533c9' AND n.node_key = t.node_key AND md5(n.config::text) = t.md5;
-- esperado: UPDATE 4. Si no, ROLLBACK.
SELECT b.node_key, b.md5_before, md5(n.config::text) AS md5_after, n.config->>'mark_payment_pending_24h' AS flag
  FROM _before b JOIN flow_nodes n ON n.id = b.id ORDER BY 1;
COMMIT;
```
Reversión (por `node_key` y flow): `UPDATE flow_nodes SET config = config - 'mark_payment_pending_24h' WHERE flow_id = '0ccac5ae-8f7b-4ebb-9f60-e77f296533c9' AND node_key IN ('send_message_2','send_message_5','send_message_8','send_message_12');` y comprobar que `md5(config::text)` vuelve a los valores previos de la tabla.
Opcional (solo si el dueño lo decide): igual para `flow_id = 'e3e047fd-…'`, `node_key = 'send_message'`, md5 previo `8aea91a1d7b0464524ae7630354aa5fa`.

## C. Respuestas rápidas (envío manual): flag `quick_replies.mark_payment_pending` (default false)
Candidatas reales de la cuenta de producción: «Metodos de pago» (`7e5fe7fa-5960-42b3-8352-f7717edb81f8`, Yape/Plin) y «INTERBANK» (`c96f39b9-25b7-4df6-8803-af013be5a9d9`, cuenta bancaria); «Yape20/30/40/50» dicen «para agendar su pedido necesitamos lo siguiente» (no son instrucciones de pago). La decisión de cuáles marcar es del dueño; el despliegue no cambia ninguna fila.
- Por la interfaz (recomendado): Configuración → Respuestas rápidas → editar la respuesta → casilla «Marca “Pago pendiente” 24 h al enviarla» → Guardar. Solo propietario, administrador o supervisor de esa cuenta ven la casilla y el servidor lo exige.
- Alternativa SQL (una fila, con guardas):
```sql
UPDATE quick_replies SET mark_payment_pending = true
WHERE id = '7e5fe7fa-5960-42b3-8352-f7717edb81f8' AND kind = 'text' AND title = 'Metodos de pago';
-- esperado: UPDATE 1
```
Reversión: `UPDATE quick_replies SET mark_payment_pending = false WHERE id = '…';` (no borra marcadores ya creados; caducan solos a las 24 h).
Comportamiento: el marcador solo se escribe si se envía **sin editar** (comparación con `trim`), la cuenta coincide, el flag está activo y Meta confirmó el envío; si falla la escritura del marcador el envío sigue siendo un éxito; un envío fallido no crea ni renueva; reenviar reinicia las 24 h; la respuesta del cliente no lo limpia (ningún código lo borra). Editar una respuesta marcada sin ser propietario/admin/supervisor **quita** el flag.
