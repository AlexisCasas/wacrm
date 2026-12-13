# INBOX-STAB-02B2 — aislamiento de costo de consulta y permisos (QA)
 
## Evidencia 02B1 (PASS, no mejora consistente)
PR #351, SHA 3a1bfb1fcfedf1a91958e587566dc8ce4e3ac13b, 7/7 workflows exitosos.
Log: https://github.com/AlexisCasas/wacrm/actions/runs/49143244585/job/151172813164
Artefacto: https://github.com/AlexisCasas/wacrm/actions/runs/49143244585/artifacts/16687454966

| Caso | Base ms | Índices ms | Hidratación tardía ms |
|---|---:|---:|---:|
| rare-contact | 351.60 | 346.90 | 348.94 |
| rare-message | 385.66 | 389.17 | 395.79 |
| common-contact-first | 496.40 | 496.74 | 512.20 |
| common-contact-later | 544.36 | 543.66 | 512.22 |
| common-message-first | 493.00 | 490.01 | 513.06 |
| common-message-later | 541.80 | 542.79 | 511.16 |
| literal-wildcards | 347.16 | 344.40 | 347.32 |
| no-match | 390.00 | 390.11 | 389.10 |
| phone-fragment | 350.23 | 348.69 | 355.49 |
| short-term | 681.54 | 684.84 | 635.57 |

90 mediciones, resultados ordenados equivalentes, sin fuga entre cuentas ni bloqueados. Rare-contact: Seq Scan de contacts, 39.970 filas descartadas, 30 resultados; rare-message: Bitmap Index Scan por cuenta y Bitmap Heap Scan de 20k filas, 19.980 descartadas. Ambos planes incluyen is_account_member; conversaciones incluyen conversation_operational_access. Los GIN candidatos no se utilizaron en estos casos. No hay evidencia para publicar esos índices. El costo individual de RLS aún no está medido; no se deduce causalidad productiva. 

## Experimento 02B2
Mismo fixture de 40k conversaciones; consulta original vs filtro explícito de cuenta en ambas tablas vs UNION de coincidencias de contactos (deduplica IDs). Probar con/sin índices candidatos; control diagnóstico local postgres con filtros explícitos y flag OFF para estimar diferencia, jamás ruta productiva. Las políticas RLS, funciones y permisos productivos permanecen intactos. El control privilegiado no se propone como solución ni API. Activar logística solo en fixture y comprobar comercial (15k visibles), logística (10k), supervisor (20k), sin rol (0); comparar filas y orden por cada rol. 300 mediciones previstas. Misma semántica de ILIKE, bloqueo y paginación; no alterar DNI/CE/teléfono completo. EXPLAIN ANALYZE BUFFERS en base desechable y rollback. No repetir cambios en producción.

Gate: equivalencia exacta con baseline por rol y caso; no confundir PASS con mejora. Si no hay reducción sustancial, revisar costo de política con evidencia y diseñar una alternativa separada, sin desactivar RLS. Todavía falta prueba PostgREST real, cardinalidades productivas anonimizadas y navegador autenticado. SQL aproximado, caché caliente y carga sintética; no representa timeout real de 8s. 
