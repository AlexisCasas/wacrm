# Fase 3 · Alternativas de orden de migraciones frente a producción (2026-12-04)

**Estado: evidencia de CI desechable. No se ha renumerado nada en el repositorio ni aplicado nada en producción.** Fuente: `supabase/ci/f3-migration-order-probe.sh` (workflow `f3-migration-order-probe.yml`), ejecución 47395975240 (SUCCESS) sobre la rama `qa/f3-on-olva-merge-20261204`, SHA `9af05322` (el contenido de la sonda es el mismo que en la ejecución 47394788643 sobre `9dfd7afc`; base de producción Olva `759305fb`). Todo corre en una base de datos desechable del runner.

## 1. El problema

Producción tiene aplicadas 166 versiones, la última `20261222000017`. Las 13 migraciones de Fase 3 son `20261208000000` … `20261218000000`: **las 13 son anteriores** a la última aplicada. Dependencias: las 13 se resuelven; 12 dependen de otras de Fase 3 y todas las externas existen en la línea productiva.

## 2. Alternativas probadas

| Escenario | Qué hace | Resultado observado |
|---|---|---|
| **S0** | Reproducción limpia de las 179 migraciones | 179 versiones; esquema de referencia |
| **A0** | Estado de producción (166) + Fase 3 con versiones originales, `supabase db push --local` normal | **RECHAZADO** (exit 1): «Found local migration files to be inserted before the last migration on remote database. Rerun the command with --include-all flag» |
| **A** | Igual que A0 con `--include-all` | PASS: historial 179, segundo push sin cambios, 7 suites SQL de Fase 3 + mediciones de solo lectura PASS, reaplicar los archivos transaccionales no cambia nada |
| **B** | Fase 3 **renumerada** a `20261223000000…12` (después del máximo de producción), push normal | PASS: checksums sin cambios (13), cada dependencia precede a su dependiente, orden relativo igual; push normal PASS, segundo push sin cambios (179), 7 suites SQL PASS, reaplicación sin efecto |

## 3. Comparación

| Criterio | A · `--include-all` | B · renumeración |
|---|---|---|
| Historial | 179; las 13 conservan su versión original, intercaladas antes de la última | 179; las 13 llevan versiones nuevas al final; las otras 166 idénticas |
| Orden de dependencias | correcto | correcto, relativo preservado |
| Checksums | sin cambios | el contenido no cambia (el `sha256` del manifest sigue válido); cambian **nombre y versión** en manifest |
| Esquema final | idéntico a S0 | idéntico a S0 y a A |
| Idempotencia | segundo push sin efecto; reaplicar sin efecto | ídem |
| Push normal | **rechazado** (necesita bandera) | funciona sin bandera |
| Coste en el repositorio | ninguno | renombrar 13 archivos, regenerar entradas del manifest, y **actualizar las rutas de los tests SQL** que hacen `\i` de una migración por su nombre (el probe lo detectó en `shalom-no-pickup-test`; hay más referencias en `shalom-arrival-capture-isolation-test` y `shalom-pickup-advisor-constraints-nonempty-test`, fuera de la lista del probe) |
| Riesgo operativo | depende de que el procedimiento de despliegue use siempre la bandera; olvidarla = la migración no se aplica | historial lineal; nombres diferentes a los de las ramas ya revisadas |
| Esquema `schema_migrations` en producción | inserta versiones «en el pasado» | inserta versiones nuevas |

Ambas alternativas dan **el mismo esquema final**; la diferencia es de historial y de procedimiento, no de resultado. Límite: se probó sobre una base sintética construida con las migraciones; no prueba tamaños, bloqueos ni el contenido real de producción.

## 4. Recomendación provisional: conservar las versiones originales con `--include-all` (A)

Como A y B producen **el mismo esquema** (comparación de volcados: `SCHEMA_S0_vs_A`, `SCHEMA_A_vs_B` y `SCHEMA_S0_vs_B` = IDENTICAL), la recomendación provisional es **A**: no tocar nombres, versiones, manifest ni tests, de modo que lo ya revisado y probado en #255–#260 es exactamente lo que se aplica. B queda como alternativa si el procedimiento de despliegue no puede garantizar la bandera.

**Condiciones para que A sea aceptable (todas):**
1. El procedimiento de despliegue usa `--include-all` en todos los pasos y lo verifica antes de aplicar (A0 demostró que sin la bandera el push se **rechaza**, no se omite en silencio).
2. Antes de aplicar se compara, con una consulta de solo lectura, que las versiones de Fase 3 no existen ya en el historial de producción, y que no hay otras migraciones pendientes más antiguas que no pertenezcan a Fase 3 (`--include-all` las aplicaría también).
3. El archivo `CREATE INDEX CONCURRENTLY` (`20261210000001`) se aplica aparte, fuera de transacción, con el procedimiento documentado; verificar `indisvalid` después.
4. Kit de reversión y backup fresco verificado antes de aplicar, y autorización explícita de despliegue.

**Riesgos de A:** (a) depende de la bandera: olvidarla deja Fase 3 sin aplicar; (b) el historial de producción queda con versiones «anteriores» a la última, lo que confunde herramientas que asumen orden monótono y a quien audite el historial; (c) cualquier migración antigua pendiente que no sea de Fase 3 también se aplicaría; (d) probado solo sobre una base sintética, sin tamaños, bloqueos ni contenido real. **Riesgos de B:** renombrar 13 archivos, regenerar el manifest y cambiar rutas en los tests SQL, es decir, más superficie modificada y revisada de nuevo.

**No se renumera nada y no se aplica ninguna migración en producción.** La decisión definitiva y su kit de despliegue/reversión siguen pendientes de autorización.

## 5. Alcance

Este documento solo trata compatibilidad y orden. No añade reglas de auditoría logística de Olva ni funcionalidades nuevas; D03, D04, D05 y D13 siguen pendientes y las funciones nuevas siguen apagadas por defecto.
