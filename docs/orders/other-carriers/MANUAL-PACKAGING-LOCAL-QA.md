# WACRM — embalaje de Otras agencias — QA local, incremento de preparación

**Estado:** migración y endpoint publicados en la rama de desarrollo. No se ha ejecutado PostgreSQL, CI, test suite ni aplicación web local. No hay despliegue productivo.

## Alcance de este incremento
- Tabla separada `order_manual_carrier_packaging` para registrar el inicio de embalaje manual con la boleta asociada.
- RPC `start_manual_carrier_packaging`: validación de actor logística/supervisor, pedido de la cuenta, modo explícitamente manual, boleta del mismo pedido, inexistencia de envío Shalom y no haber comenzado el embalaje anterior.
- Bloqueo compartido por pedido con configuración de modalidad y guardia de envío Shalom.
- Protección de BD para impedir modificar la modalidad o la agencia después de iniciar el embalaje manual.
- API POST `/api/orders/logistics/orders/:orderId/manual-packaging/start` deshabilitada salvo que **ambos** flags sean `true`:
  `WACRM_MANUAL_CARRIER_WRITE_ENABLED` y `WACRM_MANUAL_CARRIER_PACKAGING_ENABLED`.

## No implementado todavía
- Envío de la plantilla por WhatsApp y registro idempotente de intentos.
- Estado Procesado tras envío confirmado; Finalizado y reapertura.
- Envío de boleta al cliente y selector visual.
- Consulta especial de pendientes antiguos.

## Regla absoluta
Los pedidos sin una fila de configuración siguen siendo Shalom. Ninguna nueva función debe modificar las rutas o reglas de voucher, OCR, Shalom, pago, plantillas o `order_logistics` existentes.

## Matriz de QA local (pendiente de ejecución)
1. Levantar PostgreSQL, Supabase y WACRM localmente con almacenamiento y cuentas ficticias aisladas. Desactivar cron, webhooks, Shalom real, WhatsApp real, ManyChat, cobros e InkaClick externos.
2. Aplicar migraciones en orden y verificar el ledger; no reutilizar datos o claves de producción.
3. Shalom implícito y explícito: `start_manual_carrier_packaging` debe devolver `manual_mode_required` sin crear filas.
4. Manual sin boleta o con boleta de otro pedido/cuenta: denegar.
5. Manual con boleta válida y sin embalaje: crear exactamente un registro.
6. Doble clic con el mismo comprobante: responder idempotentemente sin duplicar.
7. Segundo inicio con otra boleta: rechazar sin reemplazar el primer documento.
8. Intentar cambiar de Manual a Shalom o cambiar agencia después del inicio: denegar.
9. Intentar registro de guía Shalom después de activar Manual: denegar sin cambios de estado ni poller.
10. Comercial, viewer, cuenta ajena, flag de logística apagado: denegar.
11. Flags de la nueva API ausentes: HTTP 403, sin operaciones de BD.
12. Ejecutar pruebas de concurrencia (configurar modo frente a iniciar embalaje y registrar guía), analizar locks y deadlocks.
13. Verificar el flujo Shalom completo con idénticos resultados en modo implícito: voucher, OCR, embalaje, variantes de saldo, estado y tracking.
14. Verificar contra la rama productiva actual antes de incorporar vouchers/cámara/Fase 3.

## Condición de GO para QA (no producción)
- Correcciones SQL, tests y validaciones automáticas PASS.
- No se envían mensajes ni se realizan llamadas a proveedores reales.
- Se documenta rollback, datos sintéticos y aislamiento de red.
- No habilitar UI ni el flujo manual a operadores reales hasta finalizar todos los incrementos.

## Rollback local de este incremento (con respaldo y aprobación)
En una base local de prueba sin datos que se deban preservar: retirar endpoint de la imagen QA, eliminar la trigger de modo y la RPC de inicio; conservar/restaurar los datos según plan específico. No interpretar esto como permiso para eliminar datos productivos.
