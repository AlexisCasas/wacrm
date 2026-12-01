# RELEASE-TRAIN-01 - Inventario de cambios pendientes

Fecha: 2026-12-01 ~15:45Z. Referencia de producción: `62973a82`. `main` está 585 commits por detrás de esa referencia: **no sirve como base de integración**.
Solo recoge lo que existe en PR o ramas. Nada se ha integrado ni fusionado. Documento saneado.

Ningún PR abierto tiene aprobación registrada en GitHub. «Candidato» significa que hay código pendiente identificable, **no que esté aprobado**.

## 1. Candidatos con código

| Id | Qué es | PR / cabeza | Base actual | CI | Migraciones nuevas | Pruebas que faltan |
|---|---|---|---|---|---|---|
| A | Quitar un pedido solo de la lista de confirmados | #193 `382a8503` | `62973a82` | Verde (el principal al 2.º intento) y QA sintético 36/36 | `20261207000001` | Navegador |
| B | Incidencias logísticas: modelo, detección, bandeja y no recojo en Shalom (F3-01A a F3-02A) | #194 `6e75e10b`, que contiene #189, #190, #191 y #192 | `086d311e` (anterior a producción) | Verde en cada PR | `20261208000000`, `20261209000000`, `20261210000000`, `20261211000000` | Navegador; pendientes listados en el PR |
| C | Aviso interno de no recojo (F3-02B) | **Sin publicar**: rama local en desarrollo por otra sesión, sobre #194 | #194 | No ejecutado | No revisadas | Todo |

Notas sobre B, tomadas de #194: la migración de no recojo añade un disparador sobre los envíos que **escribe aunque el detector esté apagado**; el formato real de la fecha del proveedor está sin verificar; candados y rendimiento sin medir.

## 2. Iniciativas sin código

| Id | Qué es | Dónde | Estado |
|---|---|---|---|
| S | Estabilización (502 del webhook, listado y estados de pedido del Inbox, política de visibilidad, Realtime) | #195 | Propuesta; prioridad y umbrales sin aprobar |
| R | Reactivar un pedido quitado de la lista | Descripción de #193 | Idea; falta decidir quién y cómo |

## 3. Abiertos que no parecen formar parte (requieren decisión)

| PR | Observación comprobada | Acción propuesta |
|---|---|---|
| #181 (reintentos de pago) | Sus dos archivos son idénticos a producción | Cerrar sin fusionar |
| #174 (registro de migración) | Su parche ya está en producción | Cerrar sin fusionar |
| #183 (recuperación de pagos) | Difiere de producción y su CI falla | Revisar si sigue vigente |
| #171 (permisos de un disparador de llamadas) | SQL de operación, no incluido en el código de producción; no comprobé su estado en la base | Revisar aparte: es de seguridad |
| #155-#159, #161-#163, #165, #166 (sincronización con un sistema externo) | Muy por detrás de producción; sin checks en el revisado | Fuera salvo decisión expresa |
| #134, #124 | Antiguos; posiblemente sustituidos, no verificado | Revisar |
| Documentación, QA y versiones antiguas del motor de flujos | Sin funcionalidad pendiente identificada | Fuera del tren |

Además hay cambios sin commit en la pantalla de contactos y una migración sin versionar en una copia de trabajo, sin PR. No se atribuyen ni se incluyen.

## 4. Dependencias y conflictos

Simulación de fusión (`git merge-tree`, sin tocar ramas):

| Combinación | Conflictos |
|---|---|
| Producción + A | Ninguno |
| Producción + B | `supabase/release/migration-manifest.json` |
| A + B | `supabase/release/migration-manifest.json` |

- A y B también tocan `messages/en.json` y `messages/es.json`; se fusionan sin conflicto textual.
- B no contiene `20261207000000` (ya aplicada en producción); al integrar sobre `62973a82` se conserva.
- Orden de migraciones por versión: `20261207000001` antes que `20261208000000` en adelante.
- C depende de B.

## 5. Riesgos

| Riesgo | Afecta a |
|---|---|
| Un solo despliegue grande: más difícil atribuir un fallo | Todo el tren |
| La vuelta atrás revierte la imagen, no las migraciones ni los datos; sin respaldo nuevo | Todo el tren |
| Disparador que escribe en la transacción de actualización de envíos | B |
| Pedidos ocultos no gestionables desde la lista y sin deshacer | A |
| La capacidad del servidor no pasa hoy el control de despliegue | Todo el tren |
| 39 archivos de prueba se omiten en CI (necesitan base de datos u otros servicios): pagos 8 de 16, logística 14 de 55 (clasificación aproximada por nombre de archivo) | Todo el tren |

## 6. Cómo verificar este inventario

`gh pr list --state open --limit 100 --json number,headRefOid,isDraft,baseRefName,updatedAt | python3 docs/ops/release-train-01/gen_inventory.py 62973a82`

## Anexo: todos los PR abiertos

PR abiertos: 63. Cabeza ya contenida en producción: 22. No contenida: 41.

### Cabeza contenida en producción (abiertos, pero su código ya está desplegado)

#188 `62973a82`, #185 `7a66a22e`, #184 `e4ec5c61`, #175 `e3b6d478`, #173 `68c5362e`, #170 `b241fee1`, #169 `3c756b38`, #168 `25a1ad74`, #167 `9076c1c8`, #164 `27413423`, #160 `566137f7`, #153 `14c5f3c8`, #152 `a9dd467e`, #151 `f75f6fed`, #146 `17c4c861`, #144 `639eb53d`, #143 `90bd9a0c`, #142 `9bc35479`, #140 `5f8f9d6b`, #138 `7eb40d59`, #137 `18380704`, #136 `f4e26fe1`

### Cabeza no contenida en producción

La columna «commits sin equivalente» usa `git cherry`: 0 significa que sus parches ya están en producción.

| PR | Cabeza | Actualizado | Borrador | Commits sin equivalente |
|---|---|---|---|---|
| #195 | `b3678ea8` | 2026-12-01 | sí | 1 |
| #194 | `6e75e10b` | 2026-12-01 | sí | 15 |
| #193 | `382a8503` | 2026-12-01 | sí | 5 |
| #192 | `c66f1597` | 2026-11-30 | sí | 10 |
| #191 | `0ec33d21` | 2026-11-30 | sí | 7 |
| #190 | `da092232` | 2026-11-30 | sí | 6 |
| #189 | `585d8138` | 2026-11-30 | sí | 3 |
| #187 | `da1c3af2` | 2026-11-30 | sí | 1 |
| #186 | `84f23f6d` | 2026-11-30 | sí | 4 |
| #183 | `7ffd2bbd` | 2026-11-28 | sí | 15 |
| #182 | `83d3ec56` | 2026-11-28 | sí | 5 |
| #181 | `c885d58c` | 2026-11-27 | sí | 1 |
| #179 | `f169057f` | 2026-11-27 | sí | 12 |
| #174 | `3a98a68d` | 2026-11-27 | sí | 0 |
| #172 | `4b107d6d` | 2026-11-25 | sí | 1 |
| #171 | `e339cd69` | 2026-11-23 | sí | 7 |
| #166 | `304741f4` | 2026-11-22 | sí | 6 |
| #165 | `472f783b` | 2026-11-22 | sí | 5 |
| #163 | `1a4090fe` | 2026-11-21 | sí | 10 |
| #162 | `c0a241b1` | 2026-11-21 | sí | 9 |
| #161 | `8a0c7eb2` | 2026-11-21 | sí | 8 |
| #159 | `e1f7e091` | 2026-11-21 | sí | 7 |
| #158 | `90fbcf3d` | 2026-11-21 | sí | 6 |
| #157 | `1b185368` | 2026-11-21 | sí | 5 |
| #156 | `8f577087` | 2026-11-21 | sí | 4 |
| #155 | `59585005` | 2026-11-21 | sí | 2 |
| #154 | `a5a1739c` | 2026-11-21 | sí | 13 |
| #148 | `7e08c6d7` | 2026-11-21 | sí | 7 |
| #141 | `9e8b545c` | 2026-11-21 | sí | 23 |
| #135 | `ad126f15` | 2026-11-20 | sí | 71 |
| #134 | `0869f58f` | 2026-11-20 | no | 1 |
| #128 | `859df205` | 2026-11-16 | sí | 1 |
| #124 | `78f8f4e9` | 2026-11-16 | sí | 15 |
| #119 | `d0f352f5` | 2026-11-14 | sí | 1 |
| #107 | `1c2fb110` | 2026-11-11 | sí | 0 |
| #103 | `54d32bcd` | 2026-11-10 | sí | 0 |
| #100 | `323a5325` | 2026-11-10 | sí | 10 |
| #80 | `9189eb7b` | 2026-11-06 | sí | 1 |
| #31 | `fbeff8e8` | 2026-10-13 | sí | 46 |
| #30 | `bf0780c5` | 2026-10-13 | sí | 42 |
| #29 | `7a784ddb` | 2026-10-13 | sí | 4 |
