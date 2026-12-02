# Otras agencias — bloqueo preventivo de carga de boletas

**Estado:** código corregido en rama GitHub, sin ejecución de QA, sin migraciones aplicadas y sin despliegue.

## Hallazgo
La ruta nueva `POST /api/orders/logistics/orders/:orderId/manual-carrier-documents` ya verificaba sesión, rol logístico y modalidad manual, pero no tenía un flag explícito de activación. Esto incumplía el criterio de mantener TODAS las operaciones de Otras agencias deshabilitadas hasta concluir QA.

## Corrección
El POST ahora requiere **ambos** valores exactos:
- `WACRM_MANUAL_CARRIER_WRITE_ENABLED=true`
- `WACRM_MANUAL_CARRIER_RECEIPT_UPLOAD_ENABLED=true`

Si falta cualquiera de los dos, responde HTTP 403 `manual_receipt_upload_not_enabled` **antes** de autenticación, lectura del cuerpo, creación de rutas de Storage o escrituras SQL. El GET de documentos no cambia. El script estático local deja el nuevo flag explícitamente en `false`.

## QA local obligatorio
1. Sin flags / uno solo / valores distintos a `true`: POST 403; cero objetos en Storage y cero registros de boletas.
2. Con flags true SOLO en ambiente local aislado: usuario de logística y pedido Manual puede cargar JPEG/PNG/WebP/PDF válidos.
3. Pedido Shalom implícito/explicito: HTTP 409 sin objeto ni registro; no OCR ni voucher de pago.
4. Comercial, viewer, otra cuenta: acceso rechazado.
5. Archivos inválidos, repetidos, excesivos y carreras de request_key: validar MIME por bytes, tamaño, idempotencia y ausencia de archivos huérfanos.
6. GET de documentos con autorización correcta: continúa siendo de solo lectura.
7. Verificar TypeScript, ESLint y SQL/RLS con PostgreSQL local sin datos ni tokens reales.
8. Regresión Shalom completa antes de considerar cualquier GO.

**NO-GO:** faltan pruebas de ejecución, acciones definitivas en UI, QA local y aprobación del despliegue. No activar ninguno de los flags en producción.
