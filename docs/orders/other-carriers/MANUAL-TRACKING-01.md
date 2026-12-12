# WACRM — Otras agencias | Incremento 01: fundamento de modalidad

**Estado:** código de migración en rama aislada. **No aplicado en ninguna base de datos. No está habilitado en la UI.**
**Compromiso:** Shalom se conserva por defecto y su lógica actual permanece sin cambios.

## Alcance implementado
- `public.order_tracking_modes`: configuración opcional por (account_id, order_id), modalidad `shalom|manual`, agencia libre solo en modalidad manual.
- Si no existe registro, los futuros consumidores deben interpretar **`shalom`**. La migración no hace backfill de pedidos.
- `public.order_tracking_mode_events`: auditoría append-only mediante RPC (cambio de modalidad, actor, fecha y agencia anterior/nueva).
- `public.configure_order_tracking_mode`: RPC restringida a `service_role`, que vuelve a validar al actor con el helper existente, comprueba la pertenencia del pedido a la cuenta y utiliza el bloqueo por pedido existente. No permite cambios una vez iniciado el embalaje ni si existe un registro de envío Shalom.
- Lectura de ambas tablas restringida a roles operativos de logística mediante RLS existente.
- No toca `order_shipments`, `order_logistics`, `order_documents`, funciones del OCR, el sincronizador, pagos, plantillas ni la derivación de estados.

## Pendientes (NO implementados)
1. Ruta de API que derive cuenta y usuario de la sesión, consulte modalidad predeterminada y ejecute la RPC (nunca confiar en actor enviado por el navegador).
2. Selector de la interfaz `Shalom` / `Otras agencias` visible solo antes del embalaje.
3. Restringir el registro/poll de Shalom para pedidos manuales en las rutas adecuadas, manteniendo idéntica la lógica cuando no haya modo manual.
4. Boleta logística independiente, almacenamiento, autorización y envío al cliente; no cambiar los vouchers financieros.
5. Vía de autorización manual para embalaje con la plantilla existente y su idempotencia.
6. Estado visible Procesado al confirmarse la plantilla, finalización directa, reapertura supervisora, filtro de pendientes sin corte temporal.
7. Integración/rebase seguro con vouchers/cámara y Fase 3 conforme a la base productiva vigente.

## QA obligatoria antes de habilitar

### A. Seguridad y migración
- [ ] Aplicar únicamente en base QA vacía o anonimizada, físicamente aislada; verificar checksums, rollback y permisos.
- [ ] Sin fila de modalidad -> comportamiento Shalom, sin cambios de consultas ni registros.
- [ ] Logística/supervisor, con rol de cuenta agent+ y flag activo: cambio a manual permitido antes de iniciar embalaje.
- [ ] Comercial, viewer, sin área, cuenta ajena, flag inactivo: rechazados por API/RPC.
- [ ] Nombre de agencia vacío, demasiado largo, con caracteres de control: rechazado.
- [ ] Cambio repetido idéntico: sin evento adicional; cambio real: un evento auditable.
- [ ] Estado packing/ready_for_dispatch o packaging_started_at no nulo: cambio rechazado.
- [ ] Envío Shalom ya registrado: cambio rechazado.
- [ ] Dos cambios concurrentes: serialización por orden, sin pérdida de auditoría.
- [ ] Los usuarios `anon` y `authenticated` NO pueden ejecutar la función directamente.

### B. Regresión Shalom al implementar los siguientes incrementos
- [ ] Pedidos existentes sin configuración: Shalom, OCR, voucher, plantillas y sincronizador idénticos.
- [ ] Los mensajes de embalaje mantienen plantilla normal/variante de saldo y garantía de no duplicación.
- [ ] Estados, corte temporal y filtros actuales Shalom no cambian.
- [ ] La boleta logística NO valida pago ni crea un voucher Shalom.
- [ ] Un pedido manual no entra al poller ni a mensajes automatizados de Shalom.

## Puerta de integración
No declarar PASS ni desplegar solo por presencia de la migración. Ejecutar CI, SQL real y pruebas de regresión en QA aislado, revisar las ramas recientes y exigir aprobación expresa de producción. No tocar clientes reales ni enviar WhatsApp de prueba a clientes reales.
