# WACRM — Foto de derivación por plantilla después de 24 h (pendiente)

Fecha: 2026-12-09 (America/Lima). Cuenta afectada: Keyler. Estado: **documentado para retomar; sin implementación ni envío**.

## Solicitud y evidencia
Keyler solicita enviar una **foto adicional de una derivación realizada** a un cliente cuando la conversación de WhatsApp ya está fuera de la ventana de atención de 24 horas. En Inbox se muestra «Sesión expirada — usa una plantilla». Capturas aportadas por el usuario: (1) mensaje interno solicitando urgencia de foto adicional, (2) Inbox con chat expirado y (3) modal «Enviar plantilla» con opciones existentes. No incluir estas capturas ni números, datos financieros o de clientes en GitHub.

El usuario desea **reutilizar el modal de plantillas actual**, no reabrir artificialmente la ventana ni cambiar las reglas de Meta. En el modal se observan las plantillas: `resumen_pedido_confirmado`, `voucher_pedido_validado`, `pedido_embalado_listo_saldo`, `recordatorio_recojo_pedido`, `pedido_llegada_destino`, `pedido_embalado_listo`. Que aparezcan allí **no prueba** que acepten una imagen de derivación arbitraria.

## Hallazgo preliminar
La documentación `docs/ops/ORDER-SUMMARY-VOUCHER-TEMPLATES-20261128.md` describe `voucher_pedido_validado` con HEADER IMAGE para el **voucher validado de ese pedido**, no para una foto genérica de derivación. Algunas plantillas de embalaje también incluyen imágenes, pero tienen contenido y efectos logísticos específicos. No reutilizarlas para una foto distinta sin comprobar y respetar su finalidad, estado aprobado y categoría de Meta.

Fuera de la ventana, el envío debe usar una plantilla aprobada de la cuenta con componentes que admitan **HEADER IMAGE** (o el formato exactamente aprobado). Un mensaje de plantilla no abre por sí solo la ventana de mensajes libres; se requiere una respuesta válida del cliente para volver a escribir libremente, según las reglas aplicables. Meta puede cobrar por plantilla conforme a categoría y tarifa; no asumir gratuidad.

## Validaciones de solo lectura antes de diseñar
1. Confirmar desde la cuenta Keyler el estado `APPROVED`, idioma, categoría y componentes de las plantillas visibles, especialmente `HEADER.format` (IMAGE/TEXT/DOCUMENT).
2. Revisar cómo el modal construye `components` y cómo `src/app/api/whatsapp/send/route.ts` envía el mensaje; comprobar si el encabezado usa medios dinámicos y qué archivo está autorizado.
3. Identificar qué se entiende por «foto de derivación»: imagen del paquete, constancia logística, guía o derivación de pedido, sin confundirla con comprobante de pago.
4. Verificar si la plantilla aprobada permite esa foto y su texto sin representaciones falsas ni variables faltantes. **No** usar `voucher_pedido_validado` para una imagen que no sea voucher validado.
5. Determinar permisos (Logística/Supervisor), asociación al pedido y cuenta, privacidad, formato, tamaño, URL temporal/Media ID, idempotencia y estado enviado/fallido/incierto.
6. Revisar qué plantillas comportan transiciones de pedido/embalaje o registros automáticos; no causar efectos secundarios para solo enviar una foto.
7. Verificar coste estimado y categoría antes de pedir aprobación de envío. No llamar endpoints de envío real en QA.

## Opciones para retomar
- **Opción A (preferida si existe):** reutilizar una plantilla aprobada para foto de derivación con HEADER IMAGE dinámico y cuerpo adecuado, mediante el modal actual, sin alterar comportamiento productivo.
- **Opción B:** crear y presentar a Meta una plantilla nueva de utilidad para «constancia/foto de derivación», con encabezado IMAGE y variables apropiadas. Esperar aprobación de Meta, integrar en modal y QA antes de habilitar.
- **No viable:** adjuntar imagen libre cuando la ventana está cerrada o usar una plantilla de voucher/embalaje con imagen ajena a su finalidad.

## Criterios mínimos
- Foto correcta vinculada al pedido, no al contacto incorrecto.
- Envío exclusivamente manual por usuario autorizado, sin crons ni Flows.
- Sin modificación de estado comercial, financiero o logístico.
- Sin falsos cobros, saldos, guías ni mensajes engañosos.
- Registro en la conversación, protección contra duplicados, manejo de error Meta y resultado incierto sin reenvío automático.
- Regresión Inbox, WhatsApp, BSUID, Flow, plantillas existentes, Shalom, Olva y Fase 3.
- QA aislado y confirmación del usuario antes de cualquier envío real o despliegue.

## Límites de este registro
Solo documentación para retomarlo después de otras correcciones. No se han inspeccionado configuraciones vivas de Meta ni se ha confirmado una plantilla exacta que sirva. No se crearon nuevas plantillas, no hubo envíos, cambios de base, variables, merge ni despliegue.
