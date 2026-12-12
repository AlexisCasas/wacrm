# WACRM — filtro visual de Otras agencias — QA local

**Estado:** vista de consulta publicada en rama aislada; NO ejecutada, no es un flujo operativo aprobado. Producción y Shalom no se modificaron.

## Integración
- Componente `src/components/orders/logistics/manual-pending-preview.tsx`.
- Montado en `confirmed-orders-workspace.tsx` únicamente si `NEXT_PUBLIC_WACRM_MANUAL_CARRIER_UI_PREVIEW === 'true'` y la vista general no está deshabilitada/prohibida.
- El bloque `Seguimientos manuales` aparece separado del filtro actual de estado, búsqueda, cobranza y abandono; no cambia ninguno de esos estados ni consulta `/api/orders/confirmed` para elaborar sus resultados.
- Consulta exclusiva a `GET /api/orders/logistics/manual-pending` al expandir, con paginación por cursor de 20 pedidos. El endpoint selecciona solo modalidad Manual, excluye Finalizados y no aplica cortes de antigüedad ni exclusiones de la lista normal.
- Muestra agencia, cliente, resumen y estado de embalaje; no tiene acciones de escritura ni acceso a URLs de boletas. No se conecta al drawer ni altera los estados Shalom.
- No habilitar el flag en producción antes de QA local y autorización explícita.

## Pruebas locales exigidas
1. Flag OFF: ausencia total del componente nuevo y de consultas adicionales, lista Shalom y métricas iguales a la base.
2. Flag ON + rol logística/supervisor: componente visible, sin consulta mientras esté colapsado.
3. Expandir: API de pendientes, orden correcto, valores y paginación; nuevos pedidos no duplicados.
4. 401/403 y cuenta ajena: no exponer pedidos, nombres de agencia ni información del cliente.
5. 503, timeout, respuesta incompleta: mostrar error sin afirmar 'sin pedidos'.
6. Pedido Manual antiguo y excluido de Confirmados: sigue en la lista Manual; Shalom no entra.
7. Manual Finalizado: sale de pendientes; tras reapertura autorizada, reaparece.
8. Cambiar filtros actuales de estado/cobranza/búsqueda: no modifica las consultas del panel Manual.
9. Respuestas tardías y doble pulsación: comprobar que no mezclen páginas ni dupliquen filas.
10. Vista responsive 1366/1600, teclado, foco y lectores de pantalla.
11. Corregir TypeScript/lint/Vitest/build y ejecutar migraciones SQL 00000..00014 en PostgreSQL local con datos sintéticos. Sin endpoints productivos ni mensajes reales.
12. Regresión Shalom: OCR, vouchers, plantillas, embalaje, sincronizador, estados, pagos y filtros existentes.

## Puerta de release
Esta entrega es solo UI de consulta. Faltan pruebas integrales y acciones manuales de boleta/embalaje/finalización. Estado NO-GO para despliegue o flags reales.
