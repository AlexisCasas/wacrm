# PERF-01 — QA independiente de búsqueda de conversaciones (2026-12-03)

Base productiva reportada: 0e0977d17f5fab02041622feeccd3b3cf7e65c03 (H4). Rama QA aislada; sin cambios de aplicación ni migraciones. El diagnóstico local d6b6205e y docs/ops/DIAG-REST-57014-20261203.md no están publicados/accesibles por GitHub; no se reproduce su contenido ni se presume la definición de los índices 1B/1C. Hallazgos suministrados por el usuario: 131/153 errores de búsqueda, 132/153 de un navegador móvil; medición productiva durante contención (~4s), QA ~1.3s, ~8 buffers/fila (no verificados independientemente).

## Revisión estática de la base exacta
- ConversationList usa debounce 300ms y AbortController en cleanup; el efecto se repite también con resyncToken y filtros. La cancelación protege el resultado visible, pero no demuestra que PostgreSQL interrumpa su trabajo.
- Texto libre (incluyendo un carácter) ejecuta dos ramas concurrentes (contacto y último mensaje), con páginas de 1000 y orden estable. Teléfono completo usa RPC exacta, luego ventanas de pedidos; solo sin coincidencia recurre a ramas anchas.
- fetchAll no verifica explícitamente abort entre páginas; Promise.all no cancela automáticamente la rama hermana ante error. No se ha demostrado que esto produzca tráfico real adicional.
- Preservar RLS, cuenta, contactos bloqueados, filtros, coincidencias de teléfonos completos/BSUID, paginación y errores visibles.

## QA lanzado
Pruebas de caracterización (no criterios de aceptación de un correctivo): términos cortos, ráfaga de pulsaciones, respuesta lenta/superseded, señales de cancelación, resultado obsoleto y siguiente página con señal ya abortada. Mock deliberadamente ignora abort para distinguir creación de solicitud y ejecución real. Las pruebas existentes cubren normalización, escape, paginación, fallback y aislamiento de filtros. Workflow PERF-01 ejecuta la suite enfocada y CI general corre por PR. Pendiente ver resultados.

## Pendientes antes del correctivo SQL
Recuperar informe local completo y SQL exacto de 1C y 1B; medir baseline/candidato en BD desechable con distribución/volumen comparable, RLS authenticated, filtros de cuenta y bloqueados, planes EXPLAIN (ANALYZE, BUFFERS), tiempos p50/p95 y resultados equivalentes; incluir términos de 1/2/3 caracteres, raros/comunes, móvil, teléfonos completos/fragmentos, mensaje, paginación profunda, búsqueda concurrente. No interpretar jsdom como prueba SQL ni afirmar que 1C mejora sin medición. No tocar producción ni Shalom.
