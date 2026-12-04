# WACRM Otras agencias — bloqueo de resolución manual de plantilla

**Estado: código publicado; NO ejecutado en PostgreSQL local ni aprobado.**

## Hallazgo verificable en migraciones previas
- La migración 00004 exige para un dispatch `sent` un `wamid` no vacío o una resolución `confirmed_sent`.
- La función de 00005 permitía `confirmed_sent` sin `wamid`, gracias a la excepción de resolución de su CHECK. Eso dejaba registrar la transición a Procesado sin identificación verificable del mensaje.
- La migración 00015 reemplaza **solo** `resolve_manual_packaging_dispatch` para exigir un `wamid` válido en la confirmación manual. Ante ausencia, devuelve `verified_wamid_required` sin alterar ledger ni embalaje.
- El valor suministrado debe haber sido comprobado por el operador contra la conversación/proveedor: una cadena no es prueba automática de envío. La autorización, el locking, la idempotencia y las transiciones anteriores se preservan.

## QA PostgreSQL local obligatorio (datos ficticios)
1. Migraciones 00000..00015 en orden, ejecución con PostgreSQL aislado y logs de errores conservados.
2. Dispatch `uncertain` + `confirmed_sent` con WAMID NULL / vacío / espacios: error lógico `verified_wamid_required`, dispatch `uncertain`, embalaje `packing`.
3. Dispatch `uncertain` + WAMID válido sintético: resultado `sent` + embalaje `processed` dentro de la misma transacción; confirmación repetida igual no altera registros.
4. Dispatch `uncertain` + `confirmed_not_sent`: resultado `failed`, embalaje `packing`. Reintento posterior bajo las reglas existentes de claim.
5. Dispatch de otra cuenta, cuenta inválida, usuario sin rol: sin mutación; validar SQLSTATE de permisos.
6. Ledger `sent` con otro WAMID, otro request_key o estado final: rechazar cambios contradictorios.
7. Dos operadores simultáneos: solo un resultado, sin transiciones parciales ni envío de WhatsApp.
8. Probar el caso `packaging_not_ready` con dispatch incierto: nada cambia.
9. Regresión Shalom en flujos de guías, OCR, vouchers, plantillas, pagos y sincronizador; ninguna de sus RPC se reemplaza.
10. Documentar resultados y sólo entonces considerar conectar la resolución a UI.

## Alcance del release
Esta corrección no envía WhatsApp, no aplica la migración y no autoriza producción. Siguen pendientes compilación, UI operativa y QA integral.
