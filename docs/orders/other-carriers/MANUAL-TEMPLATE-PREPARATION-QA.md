# Otras agencias — preparación de la plantilla de embalaje

**Estado: código GitHub, no compilado ni probado. Sin envíos ni despliegues.**

## Qué se añadió
Servicio de solo lectura `prepareManualPackagingTemplate` que prepara una plantilla para pedidos expresamente configurados como Manual, con embalaje iniciado y boleta asociada. Reutiliza configuración, selección de variante por saldo, plantilla aprobada, validación de parámetros y preparación del cuerpo ya existentes. No modifica las funciones de Shalom, ni llama a WhatsApp ni a la base para modificar pagos o estados.

## Reglas
- Un pedido Shalom implícito/explicito nunca usa esta función para producir el mensaje.
- Si la plantilla configurada requiere `shalom_number` o `shalom_code`, la preparación manual se rechaza (no se inventan guías).
- Las instrucciones de pago y los saldos solo se incluyen si ya son fiables bajo las reglas existentes de WACRM; no interpretar boleta logística como pago.
- Para plantillas con encabezados de imagen/documento todavía falta resolver qué recurso se adjunta exactamente (boleta logística u otra imagen), respetando el formato de la plantilla aprobada.
- Este servicio es exclusivamente server-side; NO crear endpoint que exponga DNI, variables ni datos sensibles de la plantilla al navegador.

## Pendientes antes del envío real
1. Revisar que las plantillas actuales de la cuenta sean compatibles con otras agencias; si contienen referencias específicas a Shalom, NO enviarlas sin una variante aprobada.
2. Verificar en QA local la selección por saldo, parámetros, encabezados, conversación operativa y tipos de documentos.
3. Implementar dispatch de WhatsApp usando las RPC manuales `claim -> mark sending -> finish` con pruebas de errores y resultado `uncertain`.
4. Revisar y corregir todas las migraciones 00000..00008 con PostgreSQL real; comprobar permisos, bloqueos, reintentos e idempotencia.
5. Implementar envío independiente de boleta logística, filtro en UI y selector, luego QA local integral y regresión Shalom.

## Casos QA local esenciales
- Shalom por defecto -> rechazo sin operaciones de red.
- Manual sin boleta/embalaje -> rechazo.
- Manual con configuración y plantilla aprobada, sin campos Shalom -> variables correctas.
- Plantilla con campos específicos de guía Shalom -> rechazo.
- Con saldo pendiente, selección de variante según configuración actual; saldo no confiable -> rechazo.
- Plantilla inexistente, no aprobada, con variables mal configuradas -> rechazo.
- Ninguna operación llama a WhatsApp, OCR, Shalom o escritura de pagos.
- Datos reales y contactos reales prohibidos en QA local.

**NO-GO:** La conexión con WhatsApp no está hecha. Esta publicación en GitHub no declara un envío funcional ni QA PASS.
