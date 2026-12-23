# Embalaje opcional en pedidos Shalom nuevos

Una foto del paquete que Logística o Supervisor suben desde el detalle del pedido y envían al cliente. No cambia el estado del pedido ni las barras.

## Quién la ve
Cuenta activada, pedido creado desde `packaging_notice_from`, agencia Shalom (sin modalidad manual), flujo simplificado de tres barras.
Cargar y enviar exige además: no cancelado y voucher `pending_review` o `validated`.

## Plantilla (antes de activar; coordinarlo, no se crea desde el código)
1. Administrador de WhatsApp → Plantillas → Crear. Categoría **Utilidad**, nombre `pedido_embalaje_foto`, idioma **Español (es)**.
2. Cabecera **Imagen**, con una foto de ejemplo sin datos de clientes.
3. Cuerpo:

       Hola {{1}}, te compartimos una foto del embalaje de tu pedido de {{2}} con destino a {{3}}. Es solo para tu referencia; si tienes alguna consulta, respóndenos por este mismo chat.

   Ejemplos: `Ana`, `Zapatillas`, `Piura`.
4. Enviar a revisión (Meta indica hasta 24 horas).
5. Con la plantilla aprobada: WACRM → Ajustes → Plantillas → Sincronizar. Confirmar que sigue en Utilidad; si Meta la pasó a Marketing, no activar.

WACRM no permite enviarla a revisión mientras producción no tenga `META_APP_ID` (lo exige la cabecera de imagen).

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
- La foto se ve en la sección Embalaje; el historial del chat muestra solo el texto.
- Si Meta no informa la entrega, el intento sigue «pendiente» y no se puede reenviar.
- Un estado `failed` que llegue antes de guardarse el mensaje no se refleja aquí.
- El estado de entrega se actualiza al abrir el pedido o con «Actualizar estado».
