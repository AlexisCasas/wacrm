# Kit de activación del marcador «Pago pendiente» (NO EJECUTADO)
Ver `docs/post-fix02/payment-marker-activation-kit.md`. Orden: migración 20261226000000 aplicada → imagen desplegada → `verify` → `apply` (cada paso con autorización expresa del dueño).
Los `\i` son relativos: ejecutar con el directorio de trabajo en esta carpeta (el runner lo hace con `cd`). El runner nunca imprime la conexión; el respaldo (modo 600) guarda la config completa previa de los 5 nodos y el estado previo de las 6 respuestas.
Archivo esperado de respuestas rápidas (`KIT_QR_EXPECTED`, TSV: id, title, len, md5(content_text)): lo genera una lectura de solo lectura por la sesión principal; el kit aborta si no coincide con lo que hay en la base.
