# INBOX-STAB-02B3 — filtro explícito de cuenta para búsqueda de contacto

02B2 PASS (7/7 workflows, PR #352, run 49145528470, job 151180190605). Evidencia: https://github.com/AlexisCasas/wacrm/actions/runs/49145528470/artifacts/16688788976

| Caso (flag OFF, mediana ms) | Original | Cuenta explícita | Cuenta + índices | UNION |
|---|---:|---:|---:|---:|
| rare-contact | 349.61 | 194.17 | 198.08 | 511.03 |
| phone-fragment | 348.09 | 194.54 | 197.87 | 511.04 |
| common-contact-first | 481.55 | 323.15 | 323.89 | 680.44 |
| common-contact-later | 516.20 | 361.31 | 355.74 | 710.83 |
| literal-wildcards | 349.02 | 193.37 | 193.18 | 508.25 |
| rare-message | 391.34 | 386.44 | 388.83 | 388.68 |
| short-term | 692.59 | 694.25 | 683.50 | 1216.39 |

Rare-contact por rol: comercial 349.28 ->197.23; logística 355.03 ->199.13; supervisor 352.07 ->200.03. Una medición por rol/caso. 300 mediciones totales; resultados ordenados equivalentes y RLS aprobado. Control postgres flag OFF rare-message 15.74 ms vs authenticated scoped 386.44 ms: diferencia diagnóstica no atribuible exclusivamente a una función y NO alternativa de producción. 

Decisión: añadir únicamente contact.account_id al fallback de búsqueda de contacto para términos de >=3 caracteres (umbral conservador, no se restringe la búsqueda). No añadir índices, UNION, cambios RLS ni privilegios. Búsquedas cortas, último mensaje, DNI/CE, exactas, filtros, paginación y deduplicación conservan sus rutas. La restricción es adicional a RLS y cuenta de conversación. Regresión de cliente y REST real autenticado con datos sintéticos y roles; no supone equivalencia de datos históricos inconsistentes. Preflight de producción posterior debe contar contactos/conversaciones con cuentas diferentes, sin identificadores, y bloquear despliegue si hay inconsistencias relevantes.

El benchmark anterior no reprodujo el timeout productivo ni mide tráfico real. Reducción esperada en rama de contactos, no garantía para consulta de último mensaje ni para recargas completas. Validar con DevTools y métricas antes/después de eventual despliegue. No migración ni modificación productiva. 
