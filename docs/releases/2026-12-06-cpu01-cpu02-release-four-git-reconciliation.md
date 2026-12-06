# WACRM — conciliación Git ↔ producción, 2026-12-06

**Estado:** despliegue reportado `DEPLOY PASS` por operador Claude Code; Git todavía **no integrado**. Documento basado en el reporte operativo entregado al equipo y en inspección de GitHub; **no** es una comprobación SSH independiente ni una autorización para volver a desplegar.

## 1. Inventario del estado productivo reportado

| Componente | Reporte de producción | Fuente Git fijada |
|---|---|---|
| Imagen WACRM | `wacrm-app:release-four-b0599093`, activada 2026-12-06 14:26:57 UTC, healthy | PR #283, SHA `b0599093327a034d98a9f24c9082009a6aafbdf7` |
| Imagen anterior parqueada | `wacrm-app:olva-fix02-a3aab7a1`, contenedor `wacrm-app-1-prev-20261206T142521Z` | Referencia operacional; **no** restaurada |
| CPU-01 RPC | Optimización early-filter conservada; después del wrapper `order_ui_status_closed`, cuerpo MD5 `c18c8f03…` reportado | PR #296 SHA `3382e29a7fe1cef41d4eda08110916847a93d1a0`, posteriormente ampliado por migración #297 |
| CPU-02 RLS | `wacrm_rls_ctx` y SELECT `conversations_select` preservados; ACL intactas | PR #296, mismo SHA |
| Pago pendiente | Migraciones `20261226000000` + `20261226000001` aplicadas, activaciones pendientes | PR #283 |
| Shalom direct-ready | `20261227000000` aplicada; configuración por cuenta sigue desactivada | PR #283 |
| Olva resolution | `20261228000000` aplicada; flags pendientes | PR #283 |
| Cierre administrativo | `20261229000000` **versión adaptada** aplicada, SHA-256 `44f35ab7536660bd6b6531fce8255dd361f176f5e827ef4163ba15aa09d5f0b0` | PR #297 SHA `fa5a10b49c3c4b6d9ff5679f8ac5d8881047510a` |
| Imagen previa | Aún parqueada según reporte; verificación directa futura | Operador, no Git |

Las dos migraciones de pago se ejecutaron como `postgres`; las tres posteriores como `supabase_admin` por propiedad de tablas. La función `order_ui_status_closed` quedó bajo `supabase_admin`. **No cambiar owner/ACL por estética.**

### Evidencia reportada por operador
- 32/32 chequeos de readiness 200, contenedor healthy, sin reinicios; sin errores de aplicación/PostgREST detectados en la observación 14:27–14:42 UTC.
- Pico de carga **load1 12,7** y steal **26 %** posterior al cutover; recuperación en 2–3 min. El preflight **no** cumplió (load5 máximo 6,04 y steal hasta 24–25 %) y la ejecución se realizó pese a ello.
- Sin nuevo backup por decisión explícita del PO. **Rollback de imagen no restaura datos.**
- Sin validación visual productiva del botón Finalizar, sin pruebas por roles con usuarios reales, sin suscripción Realtime viva ni pruebas end-to-end reales de Olva/DNI/vouchers. No declarar esas comprobaciones PASS.
- Rutas/health/QA sintéticos verdes y activaciones pendientes, no equivalen a funcionamiento real de todos los flujos.

Artefactos de evidencia operativa reportados en la VPS: `/opt/backups/wacrm/release-four-20261206/evidence-deploy/`. Este repositorio **no** contiene ese directorio ni se deben incorporar allí datos de clientes, secretos o logs brutos.

## 2. Situación Git verificada

| PR | Contenido / linaje | SHA HEAD | Estado a 2026-12-06 |
|---|---|---|---|
| #283 | Cuatro mejoras originales, base `feat/release-four-base-20261205` | `b0599093327a034d98a9f24c9082009a6aafbdf7` | Draft, sin merge |
| #296 | CPU-01/02, migraciones y rollback bajo `ops/cpu01-cpu02/`, base QA #295 | `3382e29a7fe1cef41d4eda08110916847a93d1a0` | Draft, sin merge |
| #297 | Ajuste **20261229** para conservar CPU-01 + QA combinado, base rama #283 | `fa5a10b49c3c4b6d9ff5679f8ac5d8881047510a` | Draft, sin merge |

PR #297 ha pasado sus checks de QA conjunto (incluidas ambas imágenes); el despliegue operativo fue independiente de merges. **La rama `main` NO se presume igual al árbol de la imagen ni a los objetos SQL productivos.**

> Punto delicado: `ops/cpu01-cpu02/migrations/20261226000001_cpu01_...` en PR #296 y `supabase/migrations/20261226000001_payment_pending_...` en #283/#297 comparten prefijo numérico pero viven en **carpetas distintas**. NO mover los SQL de CPU al ledger estándar de Supabase ni reejecutar migraciones ya instaladas para resolver esta colisión nominal.

## 3. Conciliación segura por capas

**Capa A — registro, hecha por este PR (solo documentación):**
- Fijar SHAs exactos de #283, #296 y #297, fuente del SQL `20261229` adaptado y evidencia productiva reportada.
- Mantener diferencias explícitas entre `desplegado`, `versionado en Git`, `fusionado` y `activado`.
- No cambiar el código, SQL, migraciones, flags, imágenes, despliegue ni ningún servicio.

**Capa B — candidata de código fuente (pendiente):**
1. Verificar con un operador el SHA del árbol fuente/imagen actualmente desplegada, el checksum del artefacto `release-four-candidate-b0599093...` y los archivos exactos usados.
2. Partir del último baseline de aplicación productiva correcto (no asumir que sea `main`), aplicar **exclusivamente** el delta de las cuatro mejoras del PR #283 y el ajuste #297 de la migración `20261229000000`. Evaluar relaciones de ancestros/merge-base y archivos uno por uno para evitar introducir cambios no autorizados.
3. Conservar los SQL de CPU de #296 como artefactos `ops/` identificados por hash y su rollback probado, **sin reejecutarlos ni cambiar la historia del ledger**. Los PRs QA #285–#295 no deben fusionarse en bloque al release.
4. Generar una propuesta de integración con diff mínimo, manifiesto de archivos, exclusiones y matriz de regresión; comprobar contra imagen/SQL productivos, no contra una rama elegida por conveniencia. Si la integración modifica la lógica funcional de la imagen en producción, detenerse y pedir revisión.

**Capa C — reconciliación definitiva (pendiente de validación):**
1. Crear PR de integración solo sobre rama destino aprobada y base productiva verificada, con gates de seguridad, QA conjunto, diff y attestations; ninguna migración productiva debe reaplicarse.
2. Documentar en el ledger/registro de despliegue los cambios **ya ejecutados manualmente**, junto con SHA/UTC/hashes/método y rol SQL, únicamente después de cotejar catálogo real y ledger actual.
3. No merge de #283/#296/#297 a `main` de manera directa: son ramas Draft con ancestros diferentes. No cerrar ni borrar ramas mientras se necesite su trazabilidad.
4. Si se requiere etiqueta/tag de release, elegir commit que represente **exactamente** el estado de código, previo cotejo de fuentes, hashes y árbol; no apuntar falsamente a PR #296 o #297 como si fueran por sí solos la imagen productiva.

## 4. Estado de activaciones posteriores (NO autorizadas aquí)

- Pago pendiente: 6 respuestas rápidas y 5 nodos Flow siguen pendientes de aprobación por cuenta/nodo/hashes.
- Olva: `WACRM_MANUAL_CARRIER_RECEIPT_SEND_ENABLED` y `WACRM_MANUAL_CARRIER_RECEIPT_RESOLUTION_ENABLED` siguen sin definir según operador.
- Shalom: `shalom_voucher_direct_from` no habilitado en ninguna cuenta.
- `WACRM_MANUAL_CARRIER_SEND_ENABLED` sigue sin definir; **no** activar.
- Finalizar pedido: botón desplegado y QA exitoso; verificación visual productiva pendiente.

## 5. Criterios para considerar Git reconciliado

- [x] Procedencia y SHAs documentados.
- [x] PR de documentación y plan de reconciliación aislado (sin merge).
- [ ] Árbol de la imagen productiva cotejado contra código que se propone integrar.
- [ ] Definiciones instaladas de CPU-01/02 y migración `20261229` cotejadas nuevamente con SQL versionado; evidencia sanitizada.
- [ ] Fuente de verdad del baseline productivo y rama destino identificadas formalmente.
- [ ] PR de integración de código mínimo revisado con QA conjunto verde sobre su SHA.
- [ ] Ledger documentado/verificado para las siete operaciones SQL (CPU-01, CPU-02 y cinco migraciones), sin reaplicarlas.
- [ ] Integración a rama aprobada y verificación posterior de diff/commit.
- [ ] Observabilidad normal de tráfico y pruebas en vivo de roles y UI cerradas.

**Resultado hoy: reconciliación documental preparada; reconciliación de código y `main` pendiente.** No proclamar `Git sincronizado` antes de verificar todos los puntos.

## 6. No acciones / seguridad

NO merge, NO deploy, NO reset, NO migración/rollback, NO alteración de permisos, NO backup nuevo, NO cambios en Shalom/Caddy/Dentalpin, NO activación de flags, NO envío de WhatsApp y NO pruebas que muten pedidos reales.
