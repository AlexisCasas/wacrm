# Fase 3 + línea de producción Olva · resolución reproducible de la fusión (QA, 2026-12-04)

**Estado: rama QA de verificación. La rama productiva (`759305fb`, `integ/olva-int04-20261204`) no se modifica. Sin merge, sin despliegue.**

Rama: `qa/f3-on-olva-merge-20261204` = `759305fb` + fusión de `qa/f3-cumulative3-20261204` (`98745c9a`), resuelta con `scripts/qa/f3-resolve-olva-merge.py`.

## 1. Conflictos reales (medidos con un `git merge` real)

Solo **3 archivos** entran en conflicto. Los que se esperaban (`review.ts`, `review.test.ts`, `messages/en.json`, `messages/es.json`, `f3-minimal-audit-integration.yml`) **se fusionan solos** (cambios en zonas distintas); `messages/*.json` sigue siendo JSON válido.

| Archivo | Naturaleza | Resolución |
|---|---|---|
| `supabase/release/migration-manifest.json` | Ambas líneas añaden entradas de `patch_migrations`; las claves de nivel superior son idénticas | Unión por `new_version`; una versión presente en ambas con contenido distinto aborta |
| `.github/workflows/migrations.yml` | Ambas líneas añaden pasos (9 de producción, 27 de Fase 3) | Unión por nombre de paso; los de Fase 3 se insertan tras su predecesor, conservando su orden; sin nombres duplicados |
| `.github/workflows/ci.yml` | **Semántico**: cada línea añadió su propio etiquetado de tests fallidos en el job `check`; la fusión automática dejaba dos claves `outputs:` | Política **R1** (abajo) |

Archivos solo de producción (no entran en conflicto, se conservan): los workflows `olva-*`, `other-carriers-*`, `shalom-h*`, `voucher-drafts-qa`, `perf*`, `wacrm-integ-candidate-image` y sus migraciones `20261219…20261222000017`.

## 2. Política R1 para `ci.yml` (decisión técnica, revisable)

Se conserva el `ci.yml` de Fase 3 (prueba completa obligatoria en serie + etiqueta con el archivo fallido + diagnóstico de shards no bloqueante) y se vuelve a añadir la única línea no conflictiva de producción (`workflow_dispatch`). Se descarta el job `diagnose` de producción porque ambos solo ponen nombre a un job según el test que falla; no cambia qué se ejecuta ni qué bloquea. **Alternativa:** conservar el de producción y perder el gate en serie de Fase 3; no se recomienda porque el gate en serie fue un requisito explícito de regresión. Si prefieres otra, se cambia en el resolvedor y se repite.

## 3. Cómo reproducirlo

```bash
git checkout -b qa/f3-on-olva-merge-20261204 759305fb
git merge --no-commit --no-ff origin/qa/f3-cumulative3-20261204 || true
python3 scripts/qa/f3-resolve-olva-merge.py   # solo resuelve esos 3 archivos; cualquier otro conflicto lo rechaza
git add -A && git commit
```

El resolvedor verifica además: versiones de migración únicas, `sha256` de cada entrada del manifest contra su archivo, todas las `depends_on` con archivo, `messages/*.json` y todos los workflows parseables, y pasos sin nombres duplicados.

## 4. Qué NO está resuelto

- El **orden de versiones** de las migraciones (`20261208…218` anteriores a `20261219…222017`): ver `F3-MIGRATION-ORDER-ALTERNATIVES.md`. Esta rama no renumera nada.
- La evidencia de CI sobre el commit de la rama (ver el PR).

## Edición de integración en un archivo de Olva (única)

`supabase/ci/shalom-auto-register-test.sql`, caso QA06 («un comprobante pendiente de un pedido cancelado no se puede validar»): en la línea integrada la guarda F3-05B.3 (`20261216`) rechaza **antes** con `{ok:false, reason:order_cancelled}` (`no:order_cancelled`), mientras que en la línea Olva sola el rechazo llegaba después como excepción del trigger (`ERR:…order_cancelled`). El resultado de negocio es el mismo (no se valida nada y no se registra seguimiento), así que la aserción pasa a exigir exactamente la forma estructurada; no se elimina ni se relaja el test. `f3-verify-olva-preserved.py` admite esta única edición solo si el diff contra producción es exactamente 1 línea sustituida y 2 de comentario; cualquier otro cambio en ese archivo hace fallar la verificación (control negativo comprobado).

## Incorporación de #261 (kit de auditoría VPS)

El candidato integral incluye también `docs/f3-vps-qa-audit-blockers-20261204` (#261, `0872b245`, apilado sobre #260): fusión limpia, sin conflictos (6 archivos: workflow `f3-minimal-audit-integration.yml`, 3 documentos y 2 scripts). #261 amplía a propósito el step «Verify F3-00 VPS preflight is read-only» y las rutas de ese workflow, por eso `f3-verify-effective-workflows.py` compara contra `0872b245` (superconjunto de #260) en lugar de `98745c9a`. No añade funcionalidad de producto: son documentos y scripts de solo lectura que nunca se ejecutan en la VPS sin autorización.
