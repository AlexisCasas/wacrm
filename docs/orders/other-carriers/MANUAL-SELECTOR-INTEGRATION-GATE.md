# WACRM — integrar selector Otras agencias sin cambiar Shalom

**Estado: componente nuevo de interfaz publicado, NO montado en Detalle del pedido, escritura OFF, QA pendiente.**

## Componente creado
`src/components/orders/logistics/manual-tracking-selector.tsx`
- Usa GET `/api/orders/logistics/orders/:orderId/tracking-mode`.
- Muestra Shalom por defecto si el backend devuelve modalidad implícita (sin fila).
- La configuración manual tiene campo de agencia libre. El cambio SOLO puede habilitarse con `allowWrite=true`, pero el valor por defecto es `false`.
- El backend mantiene su propio flag OFF y permisos; no confiar en el cliente.
- Ante error de carga no muestra una falsa modalidad ni habilita cambios.
- Se escribió como componente independiente; todavía no está insertado en el drawer.

## Integración que aún NO puede activarse
El drawer actual monta `LogisticsPanel`, `ShalomSection` y `PaymentsSection` directamente desde `confirmed-orders-workspace.tsx`.
1. El selector debe ubicarse en Logística, sin alterar las demás secciones ni el diseño actual.
2. Nunca ofrecer edición de modalidad después de empezar embalaje; la protección final es SQL.
3. Al elegir Manual, ocultar / bloquear operaciones específicas de Shalom solo para ese pedido y montar panel de boleta, embalaje, Procesado/Finalizado, reapertura y filtro Manual. No esconder pagos ni reutilizar el voucher como boleta.
4. Los pedidos sin fila o con modalidad Shalom deben conservar EXACTAMENTE los paneles actuales, sus APIs, filtros, OCR, sincronizador y pagos.
5. NO activar `allowWrite` ni flags de backend hasta tener el flujo manual completo, pruebas locales y regresión Shalom.
6. Como los archivos del drawer son preexistentes, requieren edición precisa y comparación visual, no sustituir su contenido a ciegas.
7. El filtro manual debe consultar `/api/orders/logistics/manual-pending` y NO cambiar `/api/orders/confirmed`.

## QA local obligatorio
- [ ] Inspección de tipos, imports, build, lint y pruebas del selector.
- [ ] Shalom sin configuración: se representa Shalom y ninguna acción cambia el pedido.
- [ ] Manual explícito: se muestra agencia libre y documentación logística separada.
- [ ] Comercial y usuarios sin permisos: no aparece selector por respuesta 403/404.
- [ ] Error 503 en GET: estado de error sin habilitar cambios.
- [ ] `allowWrite=false`: radios inactivos, ninguna llamada POST.
- [ ] Embalaje ya iniciado: error de servidor y estado visual consistente; confirmación no cambia nada.
- [ ] Con escritura habilitada únicamente en QA, disparos dobles y concurrencia no cambian Shalom.
- [ ] Pruebas visuales comparativas a 1366/1600 px, scroll, teclado y accesibilidad.
- [ ] No acceder a Meta, Shalom, InkaClick ni datos reales durante QA local.

## Bloqueos previos al GO
La migración de modalidad manual y los 12 incrementos SQL posteriores aún requieren ejecución real en PostgreSQL local y auditoría de dependencias. No se dispone de resultado de CI/QA. No declarar la interfaz operativa ni desplegar.
