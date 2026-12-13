# INBOX-STAB-02B1 — benchmark de búsqueda (solo QA)

Base: PR #350, 12/12 workflows exitosos, sin desplegar. Auditoría VPS reporta 323/337 errores ILIKE en 24h y timeout SQL de 8s; no prueba el plan exacto ni causalidad de recarga del documento.

El flujo existente prioriza RPC exactas por teléfono normalizado y teléfono de pedido. El fallback de texto/fragmento ejecuta dos lecturas paginadas de 1000 con embed de contacto y etiquetas, OR de nombre/wa_username/teléfono y último mensaje respectivamente. No cambiar esa semántica, DNI/CE ni búsquedas por teléfono completo.

Este PR añade un experimento **no una migración**: 20k conversaciones por cuenta, dos cuentas sintéticas; RLS authenticated real; comparación baseline, GIN pg_trgm y B-tree account/activity, y selección de IDs antes de hidratar filas. Incluye coincidencias raras, comunes, acentos, comodines escapados, fragmento, término corto, ninguna coincidencia, paginación y bloqueo. Tres mediciones por caso, planes EXPLAIN ANALYZE BUFFERS, medianas, máximos, tamaño de índices y equivalencia de IDs ordenados; aislamiento y exclusión de bloqueados. SQL aproxima la consulta PostgREST; no reproduce exactamente su SQL generado, tráfico concurrente, volumen o distribución productivos. El PASS significa evidencia y equivalencia en QA, no garantiza latencia ni mejora.

Revisar logs del job y elegir solo índices/estrategia con beneficio medido; no aplicar todos automáticamente. Antes de despliegue verificar índices reales y cardinalidades por cuenta (solo lectura), evaluar costo de escritura de last_message_text y tamaño, construir concurrentemente si se autoriza. No elevar timeout de 8s, ni acotar resultados silenciosamente. La prueba real PostgREST autenticada y filtros logísticos, DNI/CE y teléfono exacto deberán continuar en regresión; la prueba de navegador sigue pendiente.

Todo ejecutado en stack desechable con guard de loopback y ROLLBACK. Sin cambios en schema de producción, ni datos, ni permisos, ni llamadas a Shalom/Meta. Referencia técnica: https://www.postgresql.org/docs/17/pgtrgm.html.

## CI-01
Primera ejecución: 6/7 workflows PASS; benchmark falló al crear el primer índice GIN por eventos de triggers diferidos pendientes tras la carga sintética. La fase baseline terminó. Se fuerza la validación de todas las restricciones diferibles antes de medir y crear índices, sin desactivar triggers, sin commit del seed y conservando ROLLBACK. Repetir benchmark completo antes de seleccionar estrategia; sin modificación productiva.
