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

Flow «PAGO O YAPE» (cuenta `c35b393f`, id `e3e047fd-3210-439f-9a62-8fbbdcd3c798`, activo, palabras clave YAPE / NUMERO DE YAPE, 825 ejecuciones): `start → send_media (imagen) → send_media_2 (imagen) → delay → send_message (409 car., «COMO AGENDAR TU PEDIDO», menciona Yape/cuenta) → delay_2 → end`.
Los datos de pago de este flow viajan en **dos imágenes** (`send_media`, `send_media_2`); el único texto es `send_message`, md5 `8aea91a1d7b0464524ae7630354aa5fa`. Hoy el motor solo honra `mark_payment_pending_24h` en `send_message`. **No se extiende el motor a `send_media`**: marcar el `send_message` final de este flow ya basta para el marcador y no requiere cambio de código. Es una **decisión del dueño** si «PAGO O YAPE» debe marcar (la instrucción de pago son las imágenes; el texto final explica cómo agendar).

Ningún otro flow activo envía instrucciones de pago. Hoy 0 nodos tienen `mark_payment_pending_24h`.

**Aprobado por el dueño (5 nodos exactos):** `send_message_12` (S/ 20), `send_message_8` (S/ 30), `send_message_5` (S/ 40), `send_message_2` (S/ 50) de «Pregunta - Métodos de pago 2.0», y el `send_message` final de «PAGO O YAPE» (md5 `8aea91a1d7b0464524ae7630354aa5fa`; **este flow pertenece a la cuenta `c35b393f`**, no a `4d04a2e0`; el kit verifica flow id **y** cuenta **y** `node_key`). Sin extender el motor a `send_media`.

## B. Kit ejecutable (no ejecutado): `scripts/release/post-fix02/`
`payment-marker-kit.sh verify|apply|revert [flows|quick-replies|all]` con `KIT_DATABASE_URL` (nunca se imprime), `KIT_BACKUP_DIR` (se crea 700) y `KIT_QR_EXPECTED` (TSV id, título, longitud, md5 del texto: lo genera una lectura de solo lectura previa de las 6 respuestas).
- **Preflight (verify, y dentro de apply/revert):** aborta con `KIT_PREFLIGHT_FAILED` si algo no coincide: flow id, cuenta del flow (`4d04a2e0` o `c35b393f` según el flow), `node_key`, tipo `send_message`, flow `active`, md5 de `config` igual al auditado (o ya aplicado: flag `true` y el resto idéntico); migración 20261226000000 aplicada; los 6 ids son exactamente los aprobados, de **una** cuenta (prefijo `4d04a2e0`), tipo texto y con título/longitud/md5 esperados.
- **apply:** respaldo previo con la config completa de los 5 nodos y el estado de las 6 respuestas (`\copy` a `KIT_BACKUP_DIR`, modo 600) → transacción con `lock_timeout 3s`, solo `config || {"mark_payment_pending_24h": true}` en esos 5 nodos y `mark_payment_pending = true` en esas 6 filas (por id **y** cuenta) → verifica exactamente 5 y 6 marcados y que ningún otro nodo/respuesta lo lleva. **Idempotente** (lo ya aplicado se salta). Imprime md5 antes/después por nodo.
- **revert:** quita la clave de esos 5 nodos y el flag de esas 6 filas, y comprueba que cada md5 vuelve al auditado. No toca nada más.
- **Prueba en CI:** `scripts/qa/post-fix02/kit-test.sh` ejecuta verify/apply/re-apply/revert y un preflight que debe rechazar un nodo modificado, sobre filas sintéticas con los mismos ids (las huellas auditadas se sustituyen en una **copia**; la lógica SQL y el runner son los mismos).

## C. Propagación de ediciones de Flows y seguridad del UPDATE directo
- El motor lee `flow_nodes` de la base en cada avance (`loadAllNodes`; el `nodeCache` es local a una invocación de recuperación). No hay caché entre procesos ni versión publicada: un cambio de `config` se ve en el **siguiente** nodo que se ejecute (las ejecuciones en curso que aún no llegaron al nodo ya marcarán; las que ya lo pasaron no).
- La ruta del editor (`PUT /api/flows/[id]` → `replace_flow_draft_atomic`) **reemplaza todo el grafo** (borra y reinserta los nodos): cambia ids y dispara los triggers por cada nodo. El `UPDATE` directo del kit modifica solo 5 filas, conserva ids y `node_key`, y dispara solo los triggers de `flow_nodes` sobre esas filas (incl. el constraint trigger diferido `bsuid_flow_autoauth_node`, ya corregido en 20261124000000; el kit lo ejercita en CI). Por eso se prefiere el `UPDATE` directo, con respaldo y verificación de md5. **¿Es el editor el procedimiento seguro?** No lo recomiendo para esto: guardar desde el editor reemplaza el grafo completo y puede pisar ediciones recientes de otra persona; el kit en cambio aborta si el md5 de cualquiera de los 5 nodos difiere de lo auditado (deriva = alguien lo editó) y no toca ningún otro nodo. Si el dueño prefiere el editor, la casilla equivalente existe: marcar `mark_payment_pending_24h` en cada uno de los 5 nodos. El editor muestra la casilla `mark_payment_pending_24h` en los nodos de texto, de modo que una edición posterior desde el editor conserva el valor.
- Riesgo residual a vigilar tras aplicar: que el trigger de autorización automática BSUID no cambie la autorización de esos flows (comparar antes/después si el dueño lo pide).

## D. Respuestas rápidas aprobadas (envío manual)
Seis, de la cuenta `4d04a2e0`: «Metodos de pago» (`7e5fe7fa-5960-42b3-8352-f7717edb81f8`), «INTERBANK» (`c96f39b9-25b7-4df6-8803-af013be5a9d9`), «Yape20» (`a41cdbdb-6f0c-4892-b23b-d5c4c25f5f9d`), «Yape30» (`69565e2f-909e-41e4-90ef-a2c51c205905`), «Yape40» (`b4c63c59-9cbe-46d9-822e-6c787891cea2`), «Yape50» (`4e69597d-da40-4c56-8007-cadb4fa0efc1`). El despliegue no cambia ninguna fila; las activa el kit (o, una a una, la casilla en Configuración → Respuestas rápidas para propietario/admin/supervisor).
Comportamiento: el marcador solo se escribe si se envía **sin editar** (comparación con `trim`), la cuenta coincide, el flag está activo y Meta confirmó el envío; si falla la escritura del marcador el envío sigue siendo un éxito; un envío fallido no crea ni renueva; reenviar reinicia las 24 h; la respuesta del cliente no lo limpia (ningún código lo borra). Editar una respuesta marcada sin ser propietario/admin/supervisor **quita** el flag.

## Prod ledger and image notes (2026-12-05, from the owner-side audit)

- The production migration ledger already has `20261224000002_shalom_historical_silent_initial` and `20261225000000_customer_template_isolation` applied. They are not in this branch's tree (it is stacked on a3aab7a1); the ledger keys are different from this PR's `20261226000000` / `20261226000001`, so there is no collision. Apply with the ledger tool, never with `--include-all` blindly.
- The candidate image does NOT include the PR #275 code (same as the live a3aab7a1). Cutting over to it must be planned with that in mind (the #275 schema is already applied and is compatible).
- Flow-kit guard: the md5 is on the node `config::text` (never `flows.updated_at`, which moves with executions) and is re-read immediately before apply. Audited md5s (2026-12-05 14:03Z): flow 0ccac5ae-8f7b-4ebb-9f60-e77f296533c9 (account 4d04a2e0): send_message_12 b8426cf2e22fcb79c6dcf99e4d23f83e, send_message_2 115b950026898a826dbb4033227c16c0, send_message_5 0b9fa653cfd1b9c60221b40f875ee1b8, send_message_8 27614592735bcd602a0e16190b3dd91d; flow e3e047fd-3210-439f-9a62-8fbbdcd3c798 (account c35b393f): send_message 8aea91a1d7b0464524ae7630354aa5fa.
- Uncertain-receipt resolution is NOT closed by this release (design only: receipt-resolution-design.md; UI = phase 2).
