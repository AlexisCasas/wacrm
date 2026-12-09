# Fase 3 - imagen candidata, solo artefacto

Estado: preparación en GitHub. Sin build aprobado, sin despliegue y sin operaciones en VPS/producción.

## Configuración del candidato (2026-12-08, tras el despliegue de las 02:20Z)

- **Rama de origen:** `integ/f3-prod-line-20261208` (PR #307). El SHA debe contener la revisión de `supabase/release/f3-production-line.txt` (`ffaa1379`, imagen productiva `wacrm-app:olva-manual-ffaa1379e9c2`). Antes de cualquier uso hay que volver a comprobar que producción no haya avanzado.
- **Variables públicas:** como la imagen productiva, `PACKAGING`, `SEND` y `PACKAGING_RESTART` de `MANUAL_CARRIER` en `false`; `ENABLED`, `SELECTOR`, `STATUS`, `RECEIPT_UPLOAD`, `RECEIPT_SEND` y `RECEIPT_WITHDRAW` en `true`; `APP_LOCALE=en`. El secreto de la clave anónima ya existía y no se leyó ni cambió.
- **Huella exigida:** `supabase/release/f3-public-config.sha256`. Si la configuración de GitHub produce otra, el build falla.
- Los interruptores de servidor (`WACRM_MANUAL_CARRIER_*`) no van en la imagen; se conservan los del contenedor productivo al desplegar.
- Fase 3 no añade variables de build ni secretos. Sus funciones se activan por cuenta en base de datos y nacen apagadas.

## Origen inmutable
- Base funcional: PR #262, SHA `75453483abd269bfa8182a278dd933779eb1f514`, PASS 9/9 en CI desechable.
- El candidato sale de la rama integrada `integ/f3-prod-line-20261208`. Cuando se ejecute, el build debe usar exactamente el HEAD completo de esa rama, que incluye el kit; no se acepta un SHA antiguo ni un nombre genérico como latest.
- Un cambio de aplicación o del workflow requiere repetir CI sobre el SHA final. El PASS de #262 no equivale al PASS de esta rama.

## Workflow
`.github/workflows/f3-candidate-artifact.yml`
- El job `contract` revisa el contrato en cada PR que toque el workflow.
- El job `build-candidate` construye **solo en un runner de GitHub** (`linux/amd64`), comprueba etiquetas y nombres de variables, arranca la imagen sin red y sin credenciales, y guarda `image.tar.gz`, `manifest.txt` y `SHA256SUMS`. No publica en registry, no toca la VPS ni aplica migraciones.
- Corre en el PR de `integ/f3-prod-line-20261208` de este repositorio (nunca de un fork), porque `workflow_dispatch` no se puede usar mientras el workflow no esté en la rama por defecto. No hacer merge para sortearlo.
- Solo admite el SHA de 40 caracteres que sea HEAD exacto de `integ/f3-prod-line-20261208` y ejecución desde dicha referencia; los cambios de rama invalidan candidatos anteriores.
- Requiere `WACRM_NEXT_PUBLIC_SUPABASE_URL`, `WACRM_NEXT_PUBLIC_SUPABASE_ANON_KEY`, `WACRM_NEXT_PUBLIC_SITE_URL` y `WACRM_NEXT_PUBLIC_APP_LOCALE`. Los valores compilados deben contrastarse **fuera de GitHub** con la imagen productiva vigente; no se puede asumir equivalencia sin evidencia.
- No incorpora `SUPABASE_SERVICE_ROLE_KEY`, secretos privados ni variables de servidor en el flujo. La comprobación por nombres de variables e historial **no garantiza** ausencia de secretos en todas las capas: revisar también el Dockerfile, provenance y artefacto antes de aprobación.
- El manifiesto registra source SHA, árbol, image ID, tag, plataforma y hash de configuración pública sin imprimir credenciales. El digest SHA256 valida la transferencia del tar y del manifiesto, no la lógica de la aplicación.
- Artefacto de 7 días: si vence o cambia el SHA, reconstruir y validar de nuevo.

## Gates de release fuera de este workflow
1. Todos los checks exigidos del SHA candidato y regresiones Shalom, Olva/otras agencias, pagos, vouchers, Inbox y permisos: PASS.
2. Revisar las 15 migraciones Fase 3, manifest, historial real y dependencias (la sonda `f3-prod-line-order-probe.sh` las prueba sobre la línea productiva; producción se aplica archivo por archivo, no con `supabase db push`); excluir migraciones viejas ajenas a Fase 3. No ejecutar ninguna en producción desde este workflow.
3. `20261210000001` contiene `CREATE INDEX CONCURRENTLY`; aplicar fuera de transacción según procedimiento separado, verificando `indisvalid` y espacio/disponibilidad.
4. Autorizar preflight en VPS de solo lectura, inventariar imagen vigente y capacidad; aún **NO autorizado**.
5. Backup **fresco, completo y verificado**, plan de reversión de cambios de base y rollback de imagen; probar compatibilidad de esquema antiguo/nuevo. El rollback de imagen no revierte migraciones.
6. Cargar imagen, migrar y hacer cutover únicamente con GO separado del responsable, ejecutado por Claude Code; verificar salud, error 5xx y funcionalidad tras el cambio.
7. Mantener las funcionalidades nuevas apagadas por defecto; D03, D04, D05 y D13 siguen pendientes. Auditoría específica de Olva **fuera del alcance original de Fase 3**.

NO-GO para despliegue hasta cierre documental, evidencias y aprobación explícita.

## Bloqueo de paridad de Olva y otras agencias (control de compilación)

El Dockerfile de la línea productiva define **nueve** banderas `NEXT_PUBLIC_WACRM_MANUAL_CARRIER_*` con valor predeterminado `false`. Esos valores se incorporan al frontend en la compilación. Por tanto, construir la imagen sin transmitir las banderas podría desactivar funciones existentes del seguimiento manual, incluso aunque todos los tests de aplicación pasen.

El workflow exige las nueve variables explícitas en GitHub Actions (`vars.WACRM_NEXT_PUBLIC_WACRM_MANUAL_CARRIER_*`; los nombres completos se ven en el YAML). Solo acepta el valor literal `true` o `false` y aborta si alguna está ausente; transmite las nueve al Dockerfile y las incorpora a la huella de configuración de compilación. La aceptación sintáctica **no prueba su paridad productiva**. Antes de autorizar el build destinado a producción, un operador debe comprobar de forma segura las nueve configuraciones reales de la imagen productiva vigente y las cuatro `NEXT_PUBLIC` anteriores. Si no se conocen, estado BLOCKED; no asumir `false` ni modificar la configuración productiva.

Un artefacto construido no autoriza cargarlo ni desplegarlo.

### Control automático de deriva Dockerfile/workflow

El job `contract` compara los `ARG NEXT_PUBLIC_WACRM_MANUAL_CARRIER_*` definidos en el Dockerfile con los `--build-arg` del workflow, las variables GitHub Actions de compilación y su presencia en la huella de configuración. Falla si la lista cambia o pierde un valor, antes de construir la imagen. Este control es **estático**: no sustituye comparar los valores reales de producción.

### Comprobación exacta de la huella de compilación

El job `contract` identifica la línea que alimenta `/tmp/f3-public-config.sha256`, extrae las banderas incluidas en el `printf` y compara exactamente con los ARG del Dockerfile. Mencionar una variable en otro bloque del workflow ya no resulta suficiente. La paridad de **valores** reales frente a producción sigue pendiente y bloquea el artefacto definitivo.

## Verificación offline del artefacto (antes de una carga autorizada)

El script `scripts/qa/f3-verify-candidate-artifact.sh` exige cuatro argumentos: carpeta del artefacto, SHA del commit aprobado (40 hex), SHA del árbol aprobado (40 hex) y SHA-256 de la configuración pública **previamente comprobada** (64 hex). Lee exclusivamente `image.tar.gz`, `manifest.txt` y `SHA256SUMS`; valida checksum, identidad, etiqueta, plataforma y declaración de no despliegue. No ejecuta `docker load`, SQL ni conexiones.

Ejemplo con valores **aportados y comprobados por el operador**, sin copiar secretos:

```bash
bash scripts/qa/f3-verify-candidate-artifact.sh /ruta/al/artefacto "$APPROVED_SHA" "$APPROVED_TREE_SHA" "$APPROVED_PUBLIC_CONFIG_SHA256"
```

El contrato del workflow ejecuta `scripts/qa/test-f3-verify-candidate-artifact.sh` con archivos sintéticos para cubrir manipulación del archivo, SHA ajeno, huella de compilación distinta, entradas extra de checksums y enlaces simbólicos. El PASS solo significa **integridad del paquete y coincidencia con expectativas suministradas**: no demuestra que el tar sea una imagen Docker funcional, que tenga configuración idéntica a producción, ni autoriza cargarlo o desplegarlo. El manifiesto no se evalúa como código.
