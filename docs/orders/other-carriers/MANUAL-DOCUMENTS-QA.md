# Otras agencias — boleta logística independiente

**Estado:** incremento de código publicado sin ejecución de SQL, build, tests, QA ni despliegue.

## Nuevos componentes
- `20261222000002_manual_carrier_documents.sql`: tabla independiente `order_manual_carrier_documents`, RLS, registro service-role solo para pedidos con modo manual explícito. No cambia `order_documents`, `order_shipments`, estados ni pagos.
- `src/lib/orders/manual-carrier-documents.ts`: verifica modalidad, tipo de archivo mediante bytes, tamaño y request_key; sube al bucket privado `order-docs`, registra metadatos con RPC y limpia la subida si se rechaza.
- `GET/POST /api/orders/logistics/orders/:orderId/manual-carrier-documents`: listar y subir boletas; sesión y permisos de logística.
- `GET /api/orders/logistics/orders/:orderId/manual-carrier-documents/:documentId/url`: URL temporal privada para mostrar boleta.
- **Aún NO existe envío de esa boleta al cliente**, selector visual, activación de embalaje manual ni cambio de estados.

## Pruebas obligatorias (QA aislado, sin datos ni teléfonos reales)
1. Aplicar las migraciones de esta rama con versiones y ledger verificados; probar rollback y verificar RLS.
2. Shalom sin modalidad / modo Shalom explícito: subir boleta manual rechazado; vouchers, OCR, pasos de embalaje y pagos sin cambios.
3. Pedido manual: cargar JPEG/PNG/WebP/PDF válido (<= 8 MiB), listar y obtener URL temporal.
4. MIME falsificado, bytes vacíos, archivo >8 MiB, clave inválida o duplicada con hash diferente: rechazados.
5. Misma clave y archivo: idempotencia sin almacenamiento duplicado; doble subida concurrente: una sola fila y sin objetos huérfanos.
6. Usuario comercial, viewer, cuenta ajena: no puede listar, subir ni leer enlace temporal.
7. Confirmar que la boleta NO se registra en `order_documents`, no inicia OCR, no valida vouchers, no cambia pagos ni estados.
8. Si se rechaza un registro después de subir: limpieza del archivo en Storage. Si falla limpieza: registrar y depurar objeto huérfano de forma segura.
9. Si el envío de boleta al cliente se desarrolla luego: autorización, privacidad, idempotencia, ventana de WhatsApp, entrega y error incierto sin doble envío.
10. Revisar compatibilidad con borradores/cámara, Fase 3 y el manifiesto de migraciones antes de combinar ramas.

## Consideraciones de liberación
- No hay habilitación en UI. La migración en GitHub **no está aplicada** en ninguna base conocida.
- Evaluar contención y bloqueo de `order_logistics_lock` en concurrencia real.
- No declarar PASS hasta ejecutar CI y PostgreSQL en QA aislado.
- Rollback se diseña por separado para preservar documentos y evitar pérdida accidental de evidencias; no borrar filas/archivos con boletas operativas.

## No alterar
La vista, filtros, pagos, vouchers, OCR, plantillas, automatización y sincronizador de Shalom se mantienen fuera del alcance de este incremento.
