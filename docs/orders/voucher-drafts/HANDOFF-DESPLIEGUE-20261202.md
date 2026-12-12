# WACRM — transferencia de despliegue PR #220 (2026-12-02)

> **ESTADO: NO-GO PRODUCTIVO.** Documento de continuidad para otra computadora/Claude Code. No constituye autorización para desplegar, migrar, hacer merge ni omitir controles.
> Las lecturas de infraestructura descritas abajo fueron compartidas por el operador y son una fotografía histórica: repetirlas antes de actuar.

## Objetivo y alcance inmutable

Un solo despliegue de las tres mejoras del PR #220, únicamente para la aplicación WACRM:
1. Drag & Drop para vouchers.
2. Guardar/editar/enviar a revisión/descartar borradores de vouchers, respetando permisos y la validación de pagos.
3. Cámara directa en Inbox para Comercial y Logística: captura, vista previa, preparación de archivos y envío manual.

**No incluir Fase 3.** No modificar los flujos de Shalom, logística, cobros, pedidos históricos, chats ni otras aplicaciones. No tocar Dentalpin ni el Caddy compartido. No correr builds ni QA pesado en la VPS productiva.

## Git y artefactos: identificadores anclados

- Repo: `AlexisCasas/wacrm`
- PR: <https://github.com/AlexisCasas/wacrm/pull/220>
- Rama del PR: `integ/vouchers-camera-20261202`
- Rama base: `integ/orders-ui-release-20261201`
- **IMAGE_SHA**: `21969e081ad3d1abe15eaef0a05bace76910eb7c`
- **KIT_SHA anterior a este documento**: `516dc7d0b667bcc1fa65416f3a06fcc4c5429b70`
- **KIT_SHA vigente**: leer HEAD real de la rama después de este commit documental; NO asumir que KIT_SHA e IMAGE_SHA son iguales.
- Base productiva esperada: `1719cfd049fd291b811bae5c92944b02276c3c94`
- Imagen productiva observada: `wacrm-app:orders-ui-1719cfd0`
- Tag candidato: `wacrm-app:vouchers-camera-21969e08`
- Build aprobado: <https://github.com/AlexisCasas/wacrm/actions/runs/46937262884>
- Artefacto: `wacrm-integ-candidate-21969e081ad3d1abe15eaef0a05bace76910eb7c`, id `15637299140`; digest externo GitHub ZIP `sha256:9eb541b49a9f33d8dfbd08ee7be57b9ce6c9cf2f95647499845df2db3ff3624a`. Caducidad informada: **2026-12-09 18:16:57 UTC**. Comprobar disponibilidad antes de usarlo.
- La huella `PUBLIC_BUILD_CONFIG_SHA256` se reportó con prefijo `bbca4580`; obtener el valor COMPLETO del artefacto y compararlo con la app viva sin mostrar secretos.

**QA de GitHub:** sobre el código integrado se informó CI, migraciones, Browser QA y control del workflow en PASS. El run `46941442861` probó `OWNER_PROCEDURE=PASS`; el último conjunto de checks del commit `516dc7d0` estaba en success. Revalidar tras cualquier nueva variación del HEAD. La imagen se construyó con IMAGE_SHA y se reportó comprobada mediante `SHA256SUMS`, `linux/amd64`, SHA de revisión, base, manifest `DEPLOYED=false`, `REGISTRY_PUSH=false` y control de secretos. No equivalen a un deploy productivo.

## Kit productivo actualmente en GitHub

Leer los archivos reales del KIT_SHA actual:
- `docs/orders/voucher-drafts/deploy-kit/PROCEDIMIENTO.md`
- `docs/orders/voucher-drafts/deploy-kit/precheck.sh`
- `docs/orders/voucher-drafts/deploy-kit/verify-kit.sh`
- `docs/orders/voucher-drafts/deploy-kit/verify-artifact.sh`
- `docs/orders/voucher-drafts/deploy-kit/backup.sh`
- `docs/orders/voucher-drafts/deploy-kit/postcheck.sh`
- `docs/orders/voucher-drafts/ROLLBACK.sql`
- `docs/orders/voucher-drafts/CAMERA-DEVICE-TEST-PROTOCOL.md`
- `docs/orders/voucher-drafts/QA-FINAL-PLAN.md`
- `supabase/migrations/20261219000000_order_voucher_drafts.sql`
- `ops/deploy/deploy.sh`, `ops/deploy/rollback.sh`.

Migración y rollback deben ejecutarse como `supabase_admin` (propietario de las tablas); `postgres` no era propietario en la inspección anterior. Las pruebas de permisos se ejecutaron en CI desechable.

**La correspondencia kit/imagen es un gate:** `verify-kit.sh` debe confirmar que el HEAD del kit desciende de IMAGE_SHA y que sus diferencias son únicamente archivos de QA/workflow/docs expresamente permitidos. Tras este commit documental, usar el HEAD exacto como KIT_SHA. Los scripts no deben recibir un SHA inventado.

**Cuidado con los IDs OCI:** `verify-artifact.sh` emite `IMAGE_ID` del índice OCI y `CONFIG_DIGEST` de la configuración; `precheck.sh` vigente permite cotejar `docker image inspect .Id` con alguno de los dos. Cualquier paso de carga requiere el artefacto íntegro, comparación efectiva de ids y revisión.

## Decisión expresa del operador: NO generar backup nuevo

El operador decidió no generar un respaldo nuevo y quiere agilizar el despliegue. Esta preferencia **no equivale a aceptar pérdidas de datos**, a autorizar ejecución con riesgos ignorados ni a omitir checks artificialmente.

**Bloqueo procedimental real:** el `PROCEDIMIENTO.md` vigente requiere `backup.sh --execute`, y `postcheck.sh` depende de `BACKUP_DIR/baseline-counts.txt`. No saltear el paso declarando PASS ni inventar evidencias. Antes de proponer deploy sin backup nuevo, comprobar si existe una vía de recuperación anterior válida y definir controles alternativos verificables para la integridad histórica. Explicar claramente la capacidad de recuperación que quedaría disponible y pedir decisión explícita del operador. Rollback SQL/aplicación no equivale a restauración de datos.

**Trabajos experimentales V3–V6:** se prepararon ZIP locales de hardening de backup, precheck/postcheck y QA de restauración sintética, pero **no fueron integrados al PR** y no tienen PASS de restauración real en CI. No considerarlos código publicado ni arrastrarlos al release por defecto: contradicen la instrucción actual de no ampliar trabajos de backup. Este documento es una transferencia, no un merge de esas propuestas.

## Estado real reciente de producción (lecturas, NO vigente garantizado)

Operador conectado por SSH a la VPS productiva desde su propio equipo; no copiar credenciales ni llaves al repositorio.

- Readiness público: `HTTP 200` y `{"status":"ready"}`.
- Imagen anterior observada en `wacrm-app-1`, contenedor `healthy`, reinicios `0`.
- PostgreSQL: `32` conexiones, `0` locks sin conceder, `0` transacciones largas, funciones de borradores ausentes y migración aún no registrada.
- RAM disponible: ~`7 GiB`. Disco libre: ~`29 GiB`.
- Cargas observadas consecutivamente (1m / 5m / 15m): `6.55 / 9.67 / 10.01`; `4.92 / 8.92 / 9.74`; `13.02 / 10.62 / 9.76`; **`14.81 / 11.52 / 10.12`**.
- Umbral requerido por el kit: **1m <=6 Y 5m <=6**, sostenidos según la política de tres lecturas.
- Uso CPU de una instantánea: `supabase-db 228.82%`, `wacrm-app-1 58.18%`, `supabase-auth 36.71%`, `dentalpin-caddy-1 24.09%`, `supabase-rest 18.15%`, `supabase-envoy 15.41%`.
- Presión CPU: `some avg10=77.41`, `avg60=72.96`, `avg300=58.75`. No se ha determinado qué consultas generan este consumo.

**NO-GO por carga** en la última observación. No matar consultas, no detener servicios ni tocar otros proyectos para reducir artificialmente el indicador. Investigar en solo lectura, evaluar otra ventana cuando haya carga baja. No ejecutar SQL de migración, `docker load`, cutover o rollback sin autorización explícita separada.

### Comandos de preflight SOLO LECTURA al conectarse a la VPS

Ejecutar bajo **Linux en SSH**, no bajo PowerShell local:

```bash
date -u
cat /proc/loadavg
free -h
df -h /
docker inspect wacrm-app-1 --format 'image={{.Config.Image}} id={{.Image}} health={{.State.Health.Status}} restarts={{.RestartCount}}'
docker ps --format 'table {{.Names}}\t{{.Status}}'
docker exec supabase-db psql -U postgres -d postgres -XAtc "SELECT count(*) FROM pg_stat_activity WHERE datname=current_database();"
docker exec supabase-db psql -U postgres -d postgres -XAtc "SELECT count(*) FROM pg_locks WHERE NOT granted;"
docker exec supabase-db psql -U postgres -d postgres -XAtc "SELECT count(*) FROM pg_stat_activity WHERE datname=current_database() AND state <> 'idle' AND xact_start < now() - interval '30 seconds';"
```

Al comprobar la disponibilidad del artefacto y el checksum, NO confundir digest ZIP de Actions con `SHA256SUMS` del tar de Docker. Inspeccionar los valores del manifest y los ids en el entorno correspondiente sin exponer valores sensibles.

## Cámara: validación pendiente

El código está incluido en la imagen, pero **NO se ejecutaron las pruebas físicas C1–C10** con Android/iPhone y WhatsApp. Se necesita entorno HTTPS aislado, roles Comercial/Logística, dispositivo físico y número/conversación de prueba autorizados; no usar pedidos o chats de clientes. El QA aislado existente en VPS fue declarado no apto: `parity-qa` contiene datos reales, los otros stacks son antiguos y Caddy es compartido. Si se decide aceptar riesgo sin esas pruebas, registrar exactamente qué no está probado y pedir confirmación expresa; nunca declarar PASS sin evidencia.

## Retención

Borradores descartados tienen estado `discarded`, pero los archivos físicos se retienen provisionalmente en bucket privado `order-docs`; no se listan ni se firman. No se definió todavía un plazo permanente ni una eliminación automática. El operador propuso mantenerlos por ahora, sin eliminación física automática dentro de este release. No introducir limpieza adicional.

## Secuencia de continuación para el nuevo Claude

1. Abrir este documento y el PR #220; comprobar HEAD, base, check-runs, artefacto no caducado y consistencia exacta de IMAGE_SHA/KIT_SHA.
2. Verificar acceso a VPS y ejecutar **solo lecturas**: load 1m/5m, readiness, contenedores, versión, recursos, conexiones, locks, transacciones, migración no aplicada y propietario de tablas.
3. Auditar el kit productivo publicado; abordar explícitamente incompatibilidad del procedimiento con 'sin respaldo nuevo' y la integridad histórica. No introducir scripts experimentales por defecto.
4. Confirmar si la prueba física de cámara continúa pendiente y obtener aceptación documentada del riesgo si se propone sin ella.
5. Entregar tabla GO/NO-GO respaldada por evidencia real. Un NO-GO por carga, recuperación o precheck debe detener el procedimiento.
6. **Solo tras un GO específico y expreso del operador** al plan exacto: efectuar, conforme a scripts validados, migración como propietario, cambio de imagen y postchecks. Vigilar salud y tener rollback operativo. No fusionar a otras ramas ni tocar Dentalpin.

**Este documento no autoriza ninguna operación productiva.** No existe despliegue nuevo confirmado. Se buscan tres mejoras juntas con Fase 3 fuera.
