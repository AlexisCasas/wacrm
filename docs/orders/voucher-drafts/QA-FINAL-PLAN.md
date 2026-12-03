# PR #220 — Validación final (QA aislado, matriz C1–C10, retención, kit) — 2026-12-02

Estado: **auditoría en solo lectura**. No se creó ningún contenedor, base de datos, red ni regla de proxy. Nada fue desplegado ni migrado.

## 1. Auditoría del entorno QA en la VPS (solo lectura)

| Aspecto | Hallazgo | Veredicto |
|---|---|---|
| Entorno QA en ejecución | **Ninguno.** Solo corren `wacrm-app-1` (producción, imagen `orders-ui-1719cfd0`), la pila `supabase-*` de producción, `dentalpin-*` y `supabase-spa-*` | No hay QA reutilizable |
| Redes/volúmenes QA residuales | 0 contenedores en `parity-qa_default`, `qa115net`, `call03b2-qa_default`; volúmenes `parity-qa-*`, `call03b2-qa-pgdata`, `search01-rpcqa-pgdata` | **Prohibido reutilizar**: `parity-qa` contiene datos reales de clientes (memoria del proyecto); los demás son de otros proyectos o fases |
| Base de datos | `supabase-db` (producción) solo tiene `postgres`, `_supabase` y `scratch_filters` (resto de la sesión de 2026-11-28, sin tocar) | No crear BD allí |
| Puertos | 80/443 los publica `dentalpin-caddy-1` (proxy compartido con otros proyectos y con `crm.globaltechup.com`); sin puerto QA libre expuesto | HTTPS público para un hostname nuevo exige tocar el proxy compartido |
| Recursos | 4 vCPU, 16 GB, sin swap; memoria disponible ≈ 6 GB; disco libre 30 GB (85 %); carga 7,2 (umbral del kit ≤ 6) | **Margen insuficiente** |
| Histórico | Caída del 2026-11-28 por carga en la VPS (ver memoria `no-heavy-load-on-prod-vps`) | Construir/levantar pila en la VPS es riesgo conocido |

**Conclusión: QA aislado NO es viable hoy en esta VPS.** Motivos: carga ya por encima del umbral, ningún entorno sintético disponible, HTTPS requiere modificar el proxy compartido (cambio operativo no autorizado) y los únicos entornos existentes contienen datos reales o son de otros proyectos.

### Alternativa concreta (recomendada)
Entorno QA **fuera de la VPS de producción**, desechable y con datos sintéticos:
1. Host temporal separado (VM pequeña o similar, ≥ 2 vCPU / 4 GB) o, mínimo, el equipo del responsable con Docker.
2. Cargar el artefacto aprobado (`wacrm-integ-candidate-21969e08…`, verificado) con `docker load`; levantar Supabase local (CLI) y aplicar las migraciones del PR sobre una BD nueva (el flujo ya probado en CI).
3. Datos: cuenta, usuarios Comercial y Logística, pedido y conversación sintéticos (`seed.mjs` del Playwright sirve de base).
4. HTTPS para Android/iPhone: túnel con TLS (p. ej. Cloudflare Tunnel o similar) o dominio de QA propio en ese host; **no** en el Caddy de producción.
5. WhatsApp: número de **prueba** de Meta (WABA de prueba) con lista de destinatarios permitidos, credenciales propias de QA; nunca las de producción y nunca clientes reales. Sin webhook productivo apuntando al QA.
6. Al terminar: destruir contenedores, volúmenes y túnel; conservar solo la evidencia sin datos de clientes.

Acciones tuyas para habilitarlo: (a) elegir el host (o autorizar uno nuevo), (b) entregar o crear el número/WABA de prueba y la lista de destinatarios, (c) indicar los teléfonos físicos y quién ejecuta, (d) autorizar el túnel/dominio de QA.

## 2. Matriz C1–C10 (Comercial y Logística; Android, iPhone, escritorio)
Casos y evidencia exigida: ver `CAMERA-DEVICE-TEST-PROTOCOL.md` (sin cambios). Resumen de la matriz a ejecutar, **todo PENDIENTE**:

| Dispositivo | Rol | C1 | C2 | C3 (envío a WA de prueba) | C4 | C5 | C6 | C7 | C8 | C9 | C10 |
|---|---|---|---|---|---|---|---|---|---|---|---|
| Android Chrome | Comercial | PEND | PEND | PEND | PEND | n/a | PEND | PEND | PEND | PEND | PEND |
| Android Chrome | Logística | PEND | PEND | PEND | PEND | n/a | PEND | PEND | PEND | PEND | PEND |
| iPhone Safari | Comercial | PEND | PEND | PEND | PEND | PEND | PEND | PEND | PEND | PEND | PEND |
| iPhone Safari | Logística | PEND | PEND | PEND | PEND | PEND | PEND | PEND | PEND | PEND | PEND |
| Escritorio | Ambos | PEND | PEND | PEND | n/a | n/a | n/a | PEND | PEND | PEND | PEND |

Adicional por rol (flujo de borradores y arrastrar/soltar, también en el QA aislado):
- Logística: guardar voucher como borrador → enviar a revisión → eliminar borrador; arrastrar y soltar un archivo en escritorio.
- Comercial: debe recibir 403/ausencia de acciones de borrador (cubierto en Playwright; repetir a mano).
- Un solo envío por foto (C3) y cero mensajes sin pulsar enviar (C2/C7).
Ninguna celda pasa a PASS sin evidencia real (captura de vista previa, captura del mensaje recibido, tamaño/tipo, fecha UTC, ejecutor).

## 3. Política vigente de retención (documentada, sin modificar)
- Al eliminar un borrador solo se marca `discarded` (eliminación lógica, estado terminal). El **archivo físico se conserva** en el bucket privado `order-docs`.
- Decisión del responsable (2026-12-02), **provisional**: no hay plazo de retención ni borrado automático ni procedimiento de borrado seguro definidos.
- Acceso: solo URL firmada de corta duración y roles existentes; los `discarded` no se listan ni se firman.
- Riesgo aceptado: un voucher subido por error puede contener datos de otro cliente y seguir almacenado.
- Pendiente de decisión del responsable: plazo, procedimiento de eliminación segura con aprobación y trazabilidad, y quién lo ejecuta.

## 4. Correspondencia kit ↔ imagen aprobada ↔ commit del PR
| Elemento | Valor verificado |
|---|---|
| Base de producción | `1719cfd0` (imagen `wacrm-app:orders-ui-1719cfd0`) — es ancestro de la release |
| Imagen aprobada | construida de `21969e081ad3d1abe15eaef0a05bace76910eb7c`, tag `wacrm-app:vouchers-camera-21969e08`, IMAGE_ID `sha256:cb06374193b1c64d0f8a0abb71a412774654e11d889239e19400f60c5a597816` (índice OCI), linux/amd64, `DEPLOYED=false`, sin push a registro |
| HEAD vigente del PR | `e5342986c99e49c0382bb96e5a7bca2f23d0e938` |
| Diferencia 21969e08 → HEAD | solo `migrations.yml`, `wacrm-integ-candidate-image.yml`, `verify-owner-procedure.sh`, `README.md`, `PROCEDIMIENTO.md`, `precheck.sh`. **Cero cambios** en `src/`, `supabase/migrations/`, `ops/` ni `package*.json` → el código de la imagen es el del HEAD |
| Migración | `20261219000000_order_voucher_drafts.sql`, sha256 `5be68f95…93bf8` |

**Desajuste del kit: CORREGIDO en el commit que incorpora este archivo.** El kit usa ahora dos SHA explícitos: `IMAGE_SHA=21969e08…` (imagen y artefacto) y `KIT_SHA` (commit definitivo del kit). Nuevos controles obligatorios, todos sin producción:
- `deploy-kit/verify-kit.sh` (solo git): `KIT_SHA` desciende de `IMAGE_SHA`, la base `1719cfd0` es ancestro, y la diferencia son solo QA/workflows/docs (cero cambios en `src/`, `supabase/`, `ops/`, dependencias, `Dockerfile`).
- `deploy-kit/verify-artifact.sh` (solo lectura del artefacto, **antes de `docker load`**): `SHA256SUMS`, `SOURCE_SHA`, etiqueta, `linux/amd64`, base, `DEPLOYED=false`, `REGISTRY_PUSH=false`, `IMAGE_ID` = digest del índice OCI, etiqueta de revisión, sin secretos, huella de configuración pública = la de la app viva.
- `precheck.sh` (ambas etapas) ejecuta los dos; en `pre-deploy`, antes de cualquier cutover, exige además que el ID de la imagen **cargada** coincida con el del artefacto.
- `deploy-kit/test-kit-offline.sh`: simulaciones seguras (positivas y negativas) sin Docker ni producción.

## 5. No hecho (por instrucción)
Sin merge, despliegue, migración productiva ni cambio en producción; sin pruebas con clientes reales; sin crear entornos en la VPS.
