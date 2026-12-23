# Embalaje opcional en pedidos Shalom nuevos

Una foto del paquete que Logística o Supervisor suben desde el detalle del pedido y envían al cliente como imagen de WhatsApp, sin plantilla ni texto. No cambia el estado del pedido ni las barras.

## Quién la ve
Cuenta activada, pedido creado desde `packaging_notice_from`, agencia Shalom (sin modalidad manual), flujo simplificado de tres barras.
Cargar y enviar exige además: no cancelado y voucher `pending_review` o `validated`.

## Cómo se envía
El mismo envío de imagen del chat (`sendMessageToConversation`, tipo `image`), sin leyenda. No usa plantillas.

- WhatsApp solo admite la imagen si el cliente escribió en las últimas 24 horas. Se usa un margen de 5 minutos (23 h 55 min).
  Fuera de la ventana no hay botón de envío, se explica el motivo y nada queda como enviado. Se puede reintentar cuando el cliente vuelva a escribir.
- Si Meta responde 131047 (ventana cerrada), al enviar o después por webhook, el intento queda como fallido con ese motivo.
- El archivo sigue privado. El historial del chat guarda `/api/orders/packaging-photos/<id>`, que solo lo sirve a quien puede ver esa conversación.
- Cuentas que envían por ManyChat: no admite imágenes; el intento falla con un mensaje claro.

## Despliegue y activación (cada paso con autorización)
1. Aplicar `supabase/migrations/20270221000000_shalom_packaging_notice.sql`. Todo queda apagado.
2. Desplegar la aplicación.
3. Activar solo la cuenta elegida, sustituyendo `<ACCOUNT_ID>`:

       UPDATE order_logistics_settings SET packaging_notice_enabled = TRUE WHERE account_id = '<ACCOUNT_ID>';

   La base de datos fija `packaging_notice_from` en ese instante. No se puede cambiar ni borrar.

## Pausa y reversión
`UPDATE order_logistics_settings SET packaging_notice_enabled = FALSE WHERE account_id = '<ACCOUNT_ID>';`
Al reanudar, los pedidos creados durante la pausa son elegibles. Volver a la imagen anterior es seguro: las tablas nuevas quedan sin uso.

## Verificación de solo lectura
    -- debe devolver 0
    SELECT count(*) FROM order_packaging_photos p JOIN order_confirmations o ON o.id = p.order_id
      JOIN order_logistics_settings s ON s.account_id = p.account_id WHERE o.created_at < s.packaging_notice_from;

## Estados de un intento
En envío → Aceptado (entrega pendiente) → Entregado; Falló (no aceptado); Aceptado y luego no entregado; Incierto (una persona lo resuelve).
Solo se permite otro envío tras un fallo, una no entrega informada por Meta o «No llegó».

## Límites
- La lista de conversaciones muestra `[image]` como último mensaje, igual que otras imágenes sin texto.
- Si Meta no informa la entrega, el intento sigue «pendiente» y no se puede reenviar.
- Si Meta aceptó el envío pero no se pudo guardar el mensaje, el intento queda incierto y lo resuelve una persona.
- El estado de entrega se actualiza al abrir el pedido o con «Actualizar estado».
