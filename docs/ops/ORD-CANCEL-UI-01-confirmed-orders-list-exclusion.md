# ORD-CANCEL-UI-01 - Exclusión de la lista de Pedidos confirmados

Estado: especificación de implementación; **NO IMPLEMENTADA NI PROBADA**.
Rama: `feat/confirmed-orders-list-exclusion-20261201`.
Base Git verificada: `62973a82db74b758cb2c464023afe12f984f3c23` (candidato de integración PR #188; **no se ha comprobado que sea la revisión activa en producción**).

## Contrato funcional aprobado
- En cada fila de **Pedidos confirmados**, mostrar papelera roja `Trash2` junto a «Ver pedido».
- Retirar solamente de esa pantalla la opción antigua «Anular pedido», si está presente en la revisión real.
- Abrir confirmación «¿Quitar pedido de la lista?»; `Cancelar` no escribe nada.
- En éxito de servidor, quitar la fila; mantener exclusión tras recargar, buscar, filtrar y paginar.
- Conservar íntegramente el pedido y todos sus estados y relaciones. Esta acción **NO es anulación**.
- La exclusión corresponde al listado de una cuenta y no debe alterar otras cuentas.

## Archivos identificados (confirmar en la revisión que use Claude)
- `src/components/orders/confirmed-orders-workspace.tsx`: filas, acción «Ver pedido», selección, filtros y paginación.
- `src/app/api/orders/confirmed/route.ts`: consulta table/RPC según filtro de estado; incluye corte histórico por cuenta.
- `src/lib/orders/confirmed-orders.ts`: control de permisos por rol y `confirmed_orders_visible_from`.
- `src/app/api/orders/confirmed/route.test.ts` y `src/components/orders/confirmed-orders-workspace.test.tsx`.

## Decisiones técnicas y guardas
1. Auditar en VPS en modo lectura imagen/revisión realmente productiva y confirmar QA existente aislado antes de generar nuevos cambios funcionales. No asumir `main` ni `62973a82` como base productiva.
2. No invocar `cancel_order_confirmation`, ni escribir en `order_cancellations`, `order_confirmations` o tablas financieras/logísticas.
3. Preferir un registro dedicado de exclusión (por `account_id` + `order_id` con unicidad y auditoría de actor/fecha) sin modificación física de órdenes. Evaluar permisos RLS/seguridad invoker y relación FK con pedido+cuenta.
4. Aplicar filtro de exclusión **antes de limit/paginación** tanto en el camino de consulta directa como en `confirmed_orders_by_ui_status`, preservando filtro `confirmed_orders_visible_from`. No excluir únicamente del array del frontend ni aplicar filtro después de la paginación.
5. Eliminar únicamente filas del listado; evitar alterar los resultados de otras vistas/servicios. El endpoint de exclusión debe ser idempotente, comprobar sesión, cuenta y rol autorizado; error = no retirar fila.
6. Cuidar propagación de clic: la papelera debe usar `stopPropagation`, sin abrir `Ver pedido`.
7. Se requiere migración aditiva solo QA y registro/checksum en manifiesto si el proceso lo exige. Sin merge ni deploy productivo.

## Pruebas obligatorias
- Alta/baja visual, cancelación del diálogo, éxito persistente, error/red, doble clic, permisos, aislamiento de cuenta y orden inválida.
- Orden/paginación/cursor en consulta directa y RPC de estados, más filtros de cobranza y corte histórico.
- Ausencia de cambios en `order_confirmations`, `order_cancellations`, pagos, saldos, logística, Shalom, Inbox, automatizaciones, mensajes y contactos.
- Lint, typecheck, tests dirigidos, build, migración y browser QA.

## Gate
**NO MERGE / NO DEPLOY EN PRODUCCIÓN**. Claude Code puede desarrollar sobre esta rama o reconstruirla desde el baseline verificado si hay divergencia; deberá informar qué hizo y por qué, y pasar pruebas en QA antes de PR de código. Ningún SQL o Docker productivo está autorizado.
