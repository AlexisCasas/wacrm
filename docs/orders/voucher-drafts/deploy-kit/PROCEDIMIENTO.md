# Procedimiento de despliegue conjunto: Drag & Drop + Borradores + Cámara

**NO EJECUTAR sin autorización expresa del responsable. Este documento es un kit preparado; nada de lo que sigue se ha ejecutado.**
Base de producción al preparar: `1719cfd0` (imagen `wacrm-app:orders-ui-1719cfd0`). Cambios: **1 migración aditiva** (`20261219000000_order_voucher_drafts.sql`) + **1 imagen**.
La cámara (#218) y el Drag & Drop (#216) son solo interfaz: no tienen pasos de base de datos.

```bash
export RELEASE_SHA=<SHA de 40 caracteres autorizado>          # HEAD de integ/vouchers-camera-20261202 (PR #220)
export IMAGE=wacrm-app:vouchers-camera-${RELEASE_SHA:0:8}
export R=/opt/apps/wacrm-releases/vouchers-camera-${RELEASE_SHA:0:8}   # checkout limpio del SHA exacto
export KIT=$R/docs/orders/voucher-drafts/deploy-kit
```

## 0. Antes de la ventana
1. Autorización escrita (SHA exacto, ventana, quién ejecuta y quién verifica).
2. CI de GitHub en PASS **sobre ese SHA**: CI, Migrations (SQL, concurrencia, prueba de rollback) y Playwright; imagen candidata construida **fuera de la VPS** por el workflow `WACRM integration candidate image` (artefacto con `SHA256SUMS` y `manifest.txt`).
3. Decisiones aceptadas: archivos de borradores descartados se conservan (provisional); pruebas físicas de cámara pendientes (ver `CAMERA-DEVICE-TEST-PROTOCOL.md`); orden relativo con Fase 3 (ver DEPLOY-PLAN §6).
4. Ventana de baja carga (07:15–09:00 UTC según el análisis previo). Comandos entre los minutos :x2 y :x8 (hay un pico cada 10 minutos).

## 1. Gate (solo lectura) — tres veces seguidas separadas un minuto
```bash
bash $KIT/precheck.sh pre-migration
```
Debe terminar en `RESULT=GO`. Cualquier `FAIL` = NO-GO: no continuar.

## 2. Backup previo (escribe solo en `/opt/backups/wacrm/vouchers-camera-<TS>`, modo 600)
```bash
bash $KIT/backup.sh              # dry-run: muestra el plan
bash $KIT/backup.sh --execute    # exporta order_documents, order_logistics, order_logistics_events + baseline de conteos
```
Anotar el directorio (`BACKUP_DIR`). Verificar `BACKUP=OK` y que `SHA256SUMS` valida. **Sin backup verificado no se migra.**

## 3. Cargar la imagen (MODIFICA solo el almacén de imágenes de Docker)
```bash
( cd <carpeta del artefacto> && sha256sum -c SHA256SUMS )
nice -n 19 ionice -c3 docker load -i wacrm-candidate-image.tar.gz
```
(`pre-deploy` se ejecuta **después** del paso 4: exige la migración registrada y las RPC presentes, además de la imagen cargada con la etiqueta de revisión correcta.)

## 4. Migración (MODIFICA la base; una transacción; bloqueo breve sobre `order_documents`)
**Se ejecuta como `supabase_admin`**: las tablas `order_documents`, `order_logistics` y `order_logistics_events` pertenecen a `supabase_admin` y `postgres` no es superusuario ni miembro de ese rol (comprobado en solo lectura el 2026-12-02), así que con `postgres` el `ALTER TABLE` fallaría con «must be owner». Es el mismo rol con el que se aplicaron las migraciones anteriores de estas tablas.
```bash
docker exec -i -e PGOPTIONS='-c lock_timeout=2s -c statement_timeout=10s' supabase-db psql -U supabase_admin -d postgres -X -v ON_ERROR_STOP=1 -1 < $R/supabase/migrations/20261219000000_order_voucher_drafts.sql
printf 'migration: supabase/migrations/20261219000000_order_voucher_drafts.sql\ncommit: %s\nsha256: 5be68f954748f0bc2f3c6e6222801ec4195beef7c28cecab30b3130da2493bf8\nrecorded_at_utc: %s\napplied_by: <operador>\nresult: COMMIT\n' "$RELEASE_SHA" "$(date -u +%Y%m%dT%H%M%SZ)" > /opt/backups/wacrm/migrations-applied/20261219000000_order_voucher_drafts.applied
```
La migración es **compatible con la aplicación actual** (nunca lee `draft`/`discarded`): si algo falla aquí, la app sigue sirviendo y no hay que revertir nada más que la migración fallida (la transacción no deja cambios parciales).

## 5. Cambio de imagen (blue/green del repositorio, sin cortes)
```bash
bash $KIT/precheck.sh pre-deploy                 # solo lectura; debe dar RESULT=GO
bash $R/ops/deploy/deploy.sh $IMAGE              # DRY-RUN: no cambia nada
bash $R/ops/deploy/deploy.sh --execute $IMAGE    # candidato en alias privado -> readiness -> ambos sirven -> intercambio -> el anterior queda aparcado
BACKUP_DIR=<dir del paso 2> bash $KIT/postcheck.sh
```
Debe terminar en `RESULT=PASS`. Observar 15 minutos: logs de la app y del gateway sin errores nuevos, webhook de WhatsApp y entrega de plantillas con conteos estables, carga del host normal.

### Verificación funcional controlada (con aprobación; un pedido de PRUEBA que designe el responsable, nunca un cliente real)
1. Borrador: guardar → recargar → seguir ahí → enviar a revisión → validar por el flujo existente. Un segundo borrador → eliminar (confirmación) → desaparece de la lista; el archivo y la fila `discarded` se conservan.
2. Arrastrar un archivo al panel de voucher → subida directa y revisión (no crea borrador).
3. Embalaje iniciado: no se puede guardar, enviar ni eliminar borradores.
4. Cámara: **ver `CAMERA-DEVICE-TEST-PROTOCOL.md`** (dispositivos físicos; hoy PENDIENTE).
5. Regresión: vouchers históricos intactos, barra de progreso logística igual, imágenes/documentos/mensajes normales del Inbox se envían como siempre.

## 6. Rollback
**Criterio inmediato:** cualquier `FAIL` de `postcheck.sh`, errores 5xx sostenidos en `/api/orders/logistics/*`, o fallo de readiness.
1. **Aplicación (rápido, sin tocar la BD; seguro con la BD ya migrada):**
   ```bash
   bash $R/ops/deploy/rollback.sh              # dry-run
   bash $R/ops/deploy/rollback.sh --execute    # vuelve al contenedor aparcado (orders-ui-1719cfd0)
   ```
2. **Base de datos (solo si hay que quitar el esquema de borradores).** Primero la aplicación anterior (no escribe `draft`/`discarded`), luego:
   ```bash
   docker exec -i -e PGOPTIONS='-c lock_timeout=2s -c statement_timeout=30s' supabase-db psql -U supabase_admin -d postgres -X -v ON_ERROR_STOP=1 < $R/docs/orders/voucher-drafts/ROLLBACK.sql
   ```
   Comportamiento **probado en CI** (`scripts/qa/voucher-drafts/verify-rollback.sh`, base desechable): conserva todos los eventos (id, fecha, documento, actor), guarda el tipo original en `detail.rolled_back_from`, pasa `draft`/`discarded` a `rejected` sin borrar filas ni rutas, restaura los CHECK y elimina las 4 funciones. **El guard `order_documents_guard()` se deja como está** (sus ramas de borrador quedan inertes porque el CHECK ya no admite esos estados): no hay paso manual de restauración. Se ejecuta como `supabase_admin` (dueño de las tablas; lo comprueba `precheck.sh`).
3. Si el SQL de rollback falla o hay duda de integridad: restaurar `order-tables.dump` del paso 2 **solo con aprobación expresa** (`pg_restore` de las tres tablas desde el directorio de backup).
4. Registrar el rollback en `migrations-applied` (renombrar el `.applied` a `.rolled-back` con fecha).

## 7. Qué NO hacer
No ejecutar nada de esto fuera de la ventana autorizada; no usar conversaciones ni pedidos reales para pruebas; no construir la imagen ni correr suites en la VPS (se construye en GitHub Actions); no fusionar a ramas protegidas sin autorización; no borrar el contenedor aparcado ni este kit.
