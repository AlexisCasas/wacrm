# WACRM — Otras agencias — filtro de pendientes manuales

**Estado:** consulta SQL y API publicadas únicamente en rama de desarrollo. Sin migraciones aplicadas, pruebas ejecutadas, integración UI ni despliegue.

## Alcance
- `pending_manual_carrier_order_ids`: función SQL SECURITY INVOKER que consulta solo pedidos de la cuenta con `tracking_mode='manual'` y `order_manual_carrier_packaging.status IS DISTINCT FROM 'finalized'`; usa permisos actuales de logística y RLS.
- Omite **solo dentro de esta consulta manual** el corte `confirmed_orders_visible_from` y las exclusiones de la lista normal. No modifica esas tablas, filtros, ni `/api/orders/confirmed`.
- Paginación keyset descendente por fecha y UUID. La API resuelve cabecera y productos con el cliente de sesión; no devuelve DNI/teléfono.
- El pedido Finalizado conserva filas, boleta, historial y mensajes; simplemente no aparece en el filtro de pendientes.
- Pedidos antiguos y excluidos no desaparecen del filtro Manual mientras sigan pendientes.
- Esta API no modifica el estado Shalom ni el modelo de UI de Shalom.

## QA local aislado — casos obligatorios
1. Sin registro de modalidad: Shalom implícito NO aparece.
2. Modalidad Shalom explícita: NO aparece.
3. Manual sin embalaje, con embalaje iniciado o Procesado: aparece.
4. Manual Finalizado: NO aparece, pero el registro y auditoría siguen accesibles.
5. Supervisor reabre Finalizado a Procesado: vuelve a aparecer.
6. Manual con `confirmed_at` anterior al corte visible: aparece.
7. Manual en `confirmed_order_list_exclusions`: aparece solo aquí, la lista normal no cambia.
8. Otros filtros estándar de Shalom, estado, finanzas y búsqueda: regresión intacta.
9. Dos manuales con misma fecha, cursores repetidos y múltiples páginas: sin duplicados/omisiones.
10. Intentar usar un cursor no válido o límite fuera de rango: HTTP 400.
11. Comercial, viewer, otra cuenta, flag de logística apagado: acceso denegado; datos segregados.
12. Sin migración o error SQL/RLS: API falla de forma explícita, no finge lista vacía.
13. Comprueba paginación y orden al cambiar un pedido a Finalizado mientras el operador consulta.
14. Asegurar que el contador y el filtro en UI no pretendan ser la lista general; esta API aún no está vinculada al panel.
15. Probar migración en PostgreSQL local con datos sintéticos, red cerrada, sin integraciones externas ni clientes reales.

## Puerta de QA
No declarar PASS sin PostgreSQL local, tests de roles y corte temporal, verificación de privacidad y regresión Shalom. No autorizar producción antes de completar envío de plantilla, boleta al cliente, selector y QA integral.