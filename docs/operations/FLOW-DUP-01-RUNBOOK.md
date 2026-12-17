# FLOW-DUP-01 — runbook de despliegue y rollback (NO ejecutado)

Código: PR #362, SHA b91bf9c22750 (main b277106d + 2 commits). Imagen candidata: `wacrm-app:flow-dup-01-b91bf9c22750`
(id sha256:d17d8a78cc85cabebabdcfd98f5eb0236e007ca2f35dfdb40a9881c2b1ad737a, construida con los 13 build-args de producción).
Imagen en vivo / destino de rollback: `wacrm-app:sheets-fix-b277106d7e9e` (sha256:541ed5c7f25f...). Ambas están cargadas en el docker de la VPS.
Artefactos: /home/deploy/releases/flow-dup-01/ (SHA256SUMS). Requiere root (deploy.sh usa /var/lock y compose root-only).

## 0. Precondiciones
- PR #362 fusionado o decisión explícita de desplegar la rama; CI verde (lo está en b91bf9c2).
- Backup lógico previo de `public.flows`/`flow_nodes` NO es necesario (la migración no toca datos), pero conviene el backup rutinario.

## 1. Migración (aditiva, 1 función; aplicar ANTES de la imagen)
```bash
cd /home/deploy/releases/flow-dup-01 && sha256sum -c SHA256SUMS
cat 20270207000000_flow_duplicate_atomic.sql | docker exec -i -e PGOPTIONS='-c lock_timeout=5s -c statement_timeout=60s' supabase-db psql -U supabase_admin -d postgres -X -v ON_ERROR_STOP=1 -1 -f -
docker exec supabase-db psql -U postgres -At -c "select to_regprocedure('public.duplicate_flow_atomic(uuid,uuid,uuid)') is not null, has_function_privilege('authenticated','public.duplicate_flow_atomic(uuid,uuid,uuid)','EXECUTE')"
# esperado: t|f
```
Registrar el .applied en /opt/backups/wacrm/migrations-applied: `node scripts/release/migration-ledger.cjs record supabase/migrations/20270207000000_flow_duplicate_atomic.sql b91bf9c22750`

## 2. Imagen (blue/green, sin caída)
```bash
sudo ops/deploy/deploy.sh wacrm-app:flow-dup-01-b91bf9c22750                 # dry-run
sudo ALLOW_DROP_HOST_PORTS=1 ops/deploy/deploy.sh --execute wacrm-app:flow-dup-01-b91bf9c22750   # solo si el dry-run pide ALLOW_DROP_HOST_PORTS
ops/deploy/verify-no-502.sh --since 15m
```
(Si la imagen no está cargada: `gunzip -c wacrm-app-flow-dup-01-b91bf9c22750.tar.gz | docker load`.)

## 3. Verificación (sin datos reales)
- `/api/health/ready` = 200. En /flows aparece "Duplicar"; duplicar un flow de prueba: sale "Copia de …", Borrador, 0 ejecuciones, mismos nodos; borrarlo.
- Un flow de otra cuenta devuelve 404 (cubierto en CI; no hace falta probar en prod).

## 4. Rollback
App (inmediato, sin tocar BD; el botón desaparece):
```bash
sudo ops/deploy/rollback.sh --execute          # vuelve al contenedor previo; o redeploy de wacrm-app:sheets-fix-b277106d7e9e
```
BD (opcional; solo borra la función, las copias creadas son flows draft normales):
```bash
docker exec -i supabase-db psql -U supabase_admin -d postgres -X -v ON_ERROR_STOP=1 -f - < flow-dup-01-rollback.sql
```
Orden seguro en cualquier dirección: imagen vieja no usa la función; la imagen nueva sin función solo da 500 al pulsar Duplicar.
