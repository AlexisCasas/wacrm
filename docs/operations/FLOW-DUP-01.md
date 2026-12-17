# FLOW-DUP-01 — Duplicar Flows

Global (todas las cuentas, sin feature flag): botón **Duplicar** en `/flows`.

## Qué hace
`POST /api/flows/[id]/duplicate` (rol `agent`+) llama a `duplicate_flow_atomic(account, user, flow)` — **una sola transacción**:

| Se copia | NO se copia |
| --- | --- |
| nombre → `Copia de <nombre actual>` (sufijo ` (2)`, ` (3)`… si ya existe en la cuenta, sin distinguir mayúsculas) | `status` (la copia SIEMPRE nace `draft`) |
| descripción, `trigger_type`, `trigger_config`, `entry_node_id`, `fallback_policy`, carpeta | `execution_count` (0), `last_executed_at` (NULL) |
| todos los `flow_nodes` (node_key, tipo, config, posición): condiciones, ramas, `execute_flow`, esperas | `flow_runs`, `flow_run_events`, esperas durables, frames de subflujo, contactos, conversaciones, mensajes |

- Las aristas viven en `config` por `node_key` → no hay reescritura de ids.
- Los `execute_flow` de la copia siguen apuntando a los **mismos** flujos destino de la cuenta; la copia nunca es destino de nadie.
- Aislamiento: la cuenta sale de la sesión; un flow de otra cuenta es "no encontrado" (404 / `P0002`) y no se escribe nada.
- Renombrar: editor existente (`PUT /api/flows/[id]`). No hay restricción UNIQUE de nombre en BD; el sufijo solo evita ambigüedad.
- Candado `FOR SHARE` sobre el original (un guardado concurrente espera) + advisory lock por cuenta para nombres.

## Despliegue
1. Migración **aditiva**: `supabase/migrations/20270207000000_flow_duplicate_atomic.sql` (una función, sin tablas/columnas; solo `service_role` la ejecuta). Aplicar ANTES de la imagen nueva (la imagen vieja no la usa → orden seguro en cualquier sentido, pero el botón falla con 500 si la imagen nueva corre sin función).
2. Imagen de la app: construir localmente con los 13 build-args de producción (ver memoria de deploy: el workflow genérico solo pasa 4). `ops/deploy/deploy.sh` requiere root en la VPS.
3. Verificación post-deploy (sin tocar datos reales): `select to_regprocedure('public.duplicate_flow_atomic(uuid,uuid,uuid)')` no nulo; en la UI duplicar un flow de prueba, comprobar que sale `Borrador`, 0 ejecuciones, y borrarlo.

## Rollback
- Aplicación: volver a la imagen anterior (el botón desaparece; nada más depende de ella).
- BD (opcional, no necesario para volver atrás): `psql -f supabase/release/flow-dup-01-rollback.sql` (solo `DROP FUNCTION`). Las copias ya creadas son flows `draft` normales y se conservan; borrarlas desde la UI si no se quieren.
- Checksum: `supabase/release/flow-dup-01-manifest.json` (verificado por `scripts/release/migration-ledger.cjs verify` y `release-manifest.test.ts`).

## Riesgos / notas
- Copiar un flow con palabra clave deja dos flows con las mismas palabras; la copia es draft, así que no dispara hasta que alguien la active (la validación de activación existente aplica).
- Nodos con medios (audios, imágenes) de la copia referencian los **mismos** archivos de la original; borrar el medio desde un flow afecta a ambos.
- `execute_flow` / esperas durables se copian tal cual a un draft; los triggers 068/069 siguen bloqueando su activación donde la ejecución no está habilitada.
- `user_id` de la copia = quien duplica (propietario de la copia), igual que al crear un flow.
