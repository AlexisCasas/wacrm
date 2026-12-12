# Fase 3 - Control de salida y autorizacion para un despliegue controlado (2026-12-05)

> **NO-GO operativo hasta cerrar todos los puntos.** Esta lista no concede permisos, no ejecuta migraciones, no modifica VPS, no habilita feature flags ni sustituye el GO expreso del responsable. Objetivo: dejar preparado el incremento ya desarrollado, no inventar funciones ni decisiones pendientes.

## Alcance exacto

- Candidato funcional: PR #262, `75453483abd269bfa8182a278dd933779eb1f514` (9 checks obligatorios PASS; #261 incorporado).
- Preparacion de artefacto: PR #277, rama `qa/f3-artifact-prep-20261205`. **Utilizar el SHA final y comprobar su CI, no reutilizar automaticamente el PASS de #262**.
- Se incluye lo ya implementado en F3-01, F3-02, F3-03A, F3-04A y F3-05B, con funciones nuevas apagadas inicialmente. El workflow CI de la linea fusionada protege regresiones de Olva/Otras y Shalom, no agrega reglas Olva a la auditoria.
- **Fuera de este despliegue:** F3-03B, F3-04B, F3-04C (decisiones D03, D04, D05 y D13 pendientes; no hay control de inventario completo). No presentar Fase 3 de negocio como 100% terminada.

## A. Puerta de codigo y artefacto (GitHub, sin VPS)

| # | Evidencia obligatoria | Estado de partida |
|---|---|---|
| A1 | Confirmar HEAD final de #277, su ascendencia desde #262, arbol exacto y PR en estado esperado | POR RECERTIFICAR |
| A2 | CI del HEAD final: contrato, lint, typecheck, suite serial, build y regresion integral (Shalom, Olva/Otras, vouchers, pagos, Inbox, roles, RLS, migrations) sin FAIL ni pending | PENDIENTE |
| A3 | Obtener *imagen real* `linux/amd64` del mismo SHA via workflow aprobado; manifest con SOURCE_SHA, TREE, IMAGE_ID, huella de configuracion publica y SHA256SUMS | NO CONSTRUIDA |
| A4 | Confirmar por fuente confiable la paridad de los cuatro `NEXT_PUBLIC_*` generales y siete `NEXT_PUBLIC_WACRM_MANUAL_CARRIER_*` respecto a la imagen productiva **vigente** (no suponer valores false) | SIN EVIDENCIA |
| A5 | No exponer secretos; inspeccionar Dockerfile, historia de imagen y variables embebidas; verificar archivo `sha256sum -c SHA256SUMS` antes de cualquier carga | PENDIENTE |

**Nota de activacion:** el workflow nuevo `f3-candidate-artifact.yml` esta en una rama no predeterminada; su `workflow_dispatch` puede no estar disponible hasta registro en la rama por defecto. **No autoriza fusionar #277 a main para sortear el bloqueo**, ni construir a partir de un SHA diferente. Si el despacho no esta disponible: A3 = BLOCKED.

## B. Puerta de migraciones y continuidad (requiere autorizacion separada)

| # | Evidencia obligatoria | Estado de partida |
|---|---|---|
| B1 | Inventariar, sin imprimir credenciales, imagen/commit **real** activo, volumenes, contenedores, salud app/DB/Auth/REST, uso CPU steal/load, memoria/disco y cron/webhooks; comparar con candidato | SIN PREFLIGHT |
| B2 | Medir en solo lectura historia efectiva de `schema_migrations`, diferencias del manifest, 13 versiones F3, otras pendientes antiguas y dependencias | SIN PREFLIGHT |
| B3 | Decidir expresamente alternativa A `--include-all` o B renumeracion: CI sintético prueba equivalencia de esquemas, **no certifica aplicacion en base productiva**. Si A, demostrar que ninguna migracion antigua ajena a F3 sera aplicada | PENDIENTE |
| B4 | Programar por separado el archivo `20261210000001` de `CREATE INDEX CONCURRENTLY`: fuera de transaccion, medicion de bloqueo/tamaño, chequeo `indisvalid`/`indisready` y recuperacion de `INVALID` | PENDIENTE |
| B5 | Medir `notifications` para VALIDATE CONSTRAINT, backfill y coste de trigger de Shalom; evitar transacciones largas, degradacion o falta de espacio | SIN MEDICIONES REALES |
| B6 | Backup completo **fresco** de BD y activos necesarios; verificar checksum, integridad y procedimiento practicable de restauracion; preservar imagen actual y estado de Compose | NO VERIFICADO |
| B7 | Ensayo del procedimiento de rollback, compatibilidad de app vieja con nuevo esquema y limites de reversion SQL; rollback de imagen **no** deshace migraciones | NO VERIFICADO |
| B8 | Preflight de rutas Caddy, webhooks, cron, otros servicios (incluido Dentalpin) y puertos, sin cambio de red/Compose no revisado; confirmar ventana y operador | PENDIENTE |

Los scripts de auditoria de VPS existentes siguen sin autorizacion en `F3-VPS-AUDIT-AUTHORIZATION-REQUEST.md`; las mediciones SQL requieren otro permiso independiente. **Un GO al despliegue final debe delimitar expresamente ambas clases de lectura y los cambios productivos, no inferirlos de este archivo.**

## C. Secuencia aprobable para Claude Code (no ejecutar desde GitHub)

1. Presentar evidencias A1-A5, B1-B8, riesgos, diffs de configuracion, plan de recuperacion y resultado **GO/NO-GO**; pedir confirmacion del SHA, ventana y operaciones exactas.
2. Ante NO-GO, **STOP** sin migrar, cargar imagen ni hacer cutover. Ante GO expreso y gates cerrados, aplicar procedimiento revisado en ventana controlada y con los permisos necesarios.
3. Verificar por separado historial de migraciones, indices `indisvalid`, invariantes de datos, salud app/DB/Auth/REST, no regresion de Shalom/Olva, Inbox, vouchers, pagos y permisos. No usar pedidos reales como datos de prueba.
4. Vigilar errores 5xx/webhooks y estabilidad; si una condicion falla, detener activaciones y ejecutar solo la recuperacion previamente aprobada y compatible con el nuevo esquema.
5. Publicar evidencia final en GitHub (SHA de aplicacion, imagen, ejecuciones CI, resultado PASS/FAIL, hora Lima, acciones realmente hechas), **sin valores secretos ni datos de clientes**. Una nota no sustituye las pruebas.

## STOP inmediato

- Candidato diferente del aprobado o trabajo Git no limpio; produccion diverge de la base revisada.
- CI rojo o pendiente; imagen sin checksum o configuracion `NEXT_PUBLIC_*` no comprobada.
- Versiones de BD inesperadas, indices invalidos, transacciones largas, disco insuficiente, backup o restauracion no validados.
- Carga de VPS alta, CPU steal elevado, degradacion de servicios/webhooks, 5xx en la ventana, permisos ambiguos o impacto no revisado sobre Shalom/Olva/Dentalpin.
- Ausencia del GO final **expreso** y alcance claro.

**Estado inicial al crear este documento: NO-GO.** La fecha objetivo no anula ninguna puerta.
