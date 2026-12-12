# DOC-01 — Búsqueda DNI / Carné de extranjería
Base: 12d5a081467e26e07093bafa553a48c3e7420dbb (main, release PR #343).
## Alcance
- Reutilizar order_confirmations.dni (TEXT) y el índice exacto existente de account_id + dni. No migración ni backfill.
- Inbox: documento numérico de longitud variable, sin truncar ni buscar por prefijos; mantener ceros iniciales. Rechazar vacío, caracteres no numéricos y tipos distintos de string. El envío se realiza explícitamente.
- API: conservar origen, sesión, cuenta, roles, fecha visible, límite de resultados y respuesta privada. Mantener límite existente de 512 caracteres del cuerpo HTTP.
- Confirmación: DNI opcional como antes, sin advertencia por longitud distinta de ocho. Advertencia por caracteres no numéricos sin bloquear datos históricos.
- Edición: etiquetas actualizadas, sin cambiar RPC ni su tope técnico histórico de 20 caracteres. No se modifica la lógica OCR, vouchers, Shalom, Olva, pagos ni la integración externa InkaClick. La vinculación de clientes en InkaClick con documentos distintos a 8 dígitos no se ha verificado.
## QA
Pruebas sintéticas de 8, 9, 10 y 12 dígitos, ceros iniciales, espacios externos, documentos inválidos, permisos y búsqueda exacta. Verificar CI antes de autorizar el despliegue.
## Despliegue / rollback
No desplegar ni fusionar hasta verificar CI y revisión. No ejecutar migraciones por DOC-01. Preparar imagen desde SHA aprobado sobre línea actual de producción, verificar health y probar búsqueda con un documento sintético o caso autorizado. Revertir imagen si falla; no se requiere rollback de datos.

## DOC-01-FIX — Preservación de producción
Se registran únicamente las líneas retiradas de los siete archivos DOC-01 y las referencias de etiquetas del diálogo de confirmación y del editor administrativo. Los valores originales de todos los catálogos de producción se conservan; se agregan claves identityDocument y warningIdentityDocument. No se modifica el verificador ni la revisión de producción de referencia. Se mantiene el idioma de respaldo existente para Orders en ko. CI pendiente de esta revisión.

### Regresión API de confirmación
Se actualiza la expectativa histórica not_8_digits a not_numeric para datos no numéricos. Se comprueba que documentos numéricos de 8, 9, 10 y 12 dígitos llegan íntegros al RPC y no generan advertencias de longitud. No se modifica la API en este correctivo.
