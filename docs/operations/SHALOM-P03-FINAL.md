# SHALOM-P03 — Cierre de la recuperación histórica (resumen técnico anonimizado)

Fecha: 11–12/12/2026. Auditoría final en solo lectura. Sin datos personales de clientes.

## Resultado
| Concepto | Valor |
|---|---|
| Casos conciliados | 50 |
| Registrados en seguimiento (5 tandas: 5+5+5+5+2) | 22 |
| Excluidos por cierre administrativo | 25 |
| Excluidos por aviso de llegada previo | 3 |
| Primeras consultas automáticas | 22/22 |
| Entregados (sin próxima consulta) | 7 |
| En destino / en tránsito | 9 / 1 |
| `not_found` | 5 |
| Avisos al cliente generados por los 22 | 0 |

Uno de los 23 previstos se cerró administrativamente el 11/12 antes de su tanda; el control de cierres de `apply-batch.sql` lo dejó fuera.

## Excepciones `not_found` (5)
- Identificador registrado = OCR = revisión humana en los 5. Comparación visual del PDF: no realizada (los PDF no tienen capa de texto y el servidor no tiene renderizador).
- Respuestas HTTP: 404 (más una 429). Reintentos según `backoffMinutes` 15/30/60/120/240/360; los reales se retrasan 5–50 min por la cola.
- Ventana de atención: `attentionWindowHours=24` desde el primer fallo (incluye 429). Al cumplirse, la siguiente consulta pasa el pedido a `requires_attention` y deja de consultarlo (16 precedentes en producción, ninguno se encontró después).
- Clasificación: 4 «guía consistente pero no encontrada», 1 «evidencia insuficiente» (1 consulta). Causa raíz no confirmada: 17 pedidos con `not_found` en 24 h y ninguno se resolvió solo.
- No se corrigió ninguna guía.

## Compuertas
Originales: circuito normal ×2 ciclos, 0 respuestas 429/60 min, ≤10 vencidas, atraso ≤15 min, sin claims vivos, 0 webhooks atascados, carga <10.
Usadas excepcionalmente (autorizado): ≤25 vencidas, atraso ≤90 min, sin espera de 1 h entre dos tandas. No son reglas permanentes. Estado actual: 0 vencidas, circuito normal; las originales se cumplen.

## Validaciones
- P01 (Refrescar): PARTIAL; 3 solicitudes reales tras el despliegue, falta QA visual del aviso.
- P02: 38 pedidos «En origen» con intervalo exacto de 360 min.
- P03: sin regresiones; 7 entregados fuera de la cola; 0 mensajes indebidos.

Pendientes: QA visual de los 5 vouchers, decisión sobre los 3 con aviso previo, revisión de los casos que pasen a `requires_attention`.
