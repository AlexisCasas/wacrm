# WACRM — Otras agencias — envío de plantilla de embalaje (QA local)

**Estado:** código en GitHub, sin ejecución de tests/SQL/WhatsApp ni despliegues. La API nueva está OFF por defecto.

## Cambios publicados
- Servicio NUEVO `sendManualPackagingTemplate`: prepara plantilla de la cuenta con las reglas existentes de saldo, comprueba acceso operativo a conversación, reclama un envío manual idempotente, lo marca `sending`, llama al servicio existente de WhatsApp y registra el resultado en el ledger MANUAL. Solo `sent` confirmado cambia el estado del embalaje manual a `processed`.
- Endpoint NUEVO `POST /api/orders/logistics/orders/:orderId/manual-packaging/send` con tres flags de activación simultáneos, inicialmente OFF: `WACRM_MANUAL_CARRIER_WRITE_ENABLED`, `WACRM_MANUAL_CARRIER_PACKAGING_ENABLED`, `WACRM_MANUAL_CARRIER_SEND_ENABLED`.
- No se modificaron las rutas, tablas ni RPC de Shalom, OCR, vouchers ni pagos.
- Esta primera versión BLOQUEA plantillas con encabezados de imagen/documento/video. Las plantillas que requieren números/códigos Shalom también se bloquean. No se eliminan ni transforman esos encabezados: deberá diseñarse la asociación correcta de multimedia manual.

## QA local obligatorio antes de habilitar
1. Levantar infraestructura LOCAL aislada (DB, Storage, Auth), datos ficticios, claves de prueba; bloquear salida real a Meta, Shalom, ManyChat, InkaClick, cobros y webhooks.
2. Ejecutar migraciones 00000..00008 en orden en PostgreSQL real local, comprobando funciones, restricciones, grants, RLS y trazabilidad.
3. Con flags OFF, POST debe devolver 403 sin llamar al proveedor.
4. Shalom implícito/explicito: rechazo; sus rutas de voucher, OCR, plantillas, estados y sincronización siguen iguales.
5. Manual sin embalaje/boleta: rechazo. Manual con plantilla apropiada, sin multimedia ni campos Shalom, claim único.
6. Dos pulsaciones con misma `request_key`: una sola llamada externa mock; respuesta replay sin segundo envío.
7. Claves distintas en paralelo: una sola salida mock, segundo claim rechazado.
8. Meta rechaza de forma definitiva: `failed`, embalaje sigue `packing`; repetir la clave bajo reglas de ledger.
9. Respuesta desconocida, timeout, fallo de persistencia o caída del proceso tras Meta: `uncertain` o `sending`; jamás reenvío automático. Resolver con comprobación humana.
10. Meta confirma: ledger `sent`, estado `processed` en la misma transacción; verificar mensaje en conversación mock.
11. Error de DB tras aceptar Meta: no reenvío; reconciliación con intervención manual.
12. Plantillas con variables de saldo deben usar balance confiable; la boleta de transporte no cambia pagos ni permite inventar saldo cero.
13. Plantillas multimedia no soportadas o con campos Shalom: 409 antes de claim; sin mensaje.
14. Comercial, viewer, cuenta ajena o acceso no autorizado a conversación: rechazo.
15. Verificar que la función `claim_manual_packaging_dispatch` ya ejecutada en PostgreSQL regresa replay y no duplica; concurrencia y deadlocks.
16. Ejecutar TypeScript typecheck, lint, unit/integration tests; revisar potenciales inconsistencias entre esquema de migración y código.

## Puntos bloqueantes antes de GO
- No está implementado todavía el envío de la foto/boleta al cliente.
- No hay selector ni filtro visual. La API de envío debe continuar OFF en producción.
- El formato de encabezados multimedia requiere una solución y pruebas específicas, sin cambiar las plantillas Shalom.
- No está ejecutado el QA local ni verificada la compatibilidad con la rama de producción vigente y módulos recientes.
- Ninguna aprobación para desplegar ni activar WhatsApp real.

## Regla definitiva
Shalom continúa por defecto, no se altera su lógica. Solo pedidos con seguimiento manual seleccionado explícitamente pueden entrar en esta vía.
