# F3-01B — AUD-02: clasificación preliminar de asociación ambigua

El matcher actual `decideMatch()` puede determinar `pending/ambiguous` cuando más de un pedido coincide con señales fuertes. El clasificador `previewAmbiguousVoucherMatch()` únicamente transforma ese resultado existente en un **candidato informativo AUD-02** si el voucher todavía espera asociación.

**No altera** el matching, los umbrales de OCR, los documentos, las cuentas, los pagos ni los pedidos. No crea incidencias y no se ejecuta automáticamente. Devuelve solo un conteo y códigos fijos, sin DNI, teléfono ni identificadores de pedidos.

**Pendientes antes de activación:** verificar que la razón y el estado de asociación se conservan en la persistencia, consultar esas evidencias con alcance de cuenta, diseñar idempotencia para las incidencias, resolver cierre/reapertura, permisos y ejecutar pruebas reales de SQL/PostgREST/QA VPS. La prueba unitaria NO constituye el cierre de AUD-02.

**Regla de consistencia:** el contador AUD-02 reutiliza `ambiguousMatchEvidence()`; dos entradas para un mismo `orderId` cuentan como una sola. Evidencias con señales inválidas o sin al menos dos pedidos distintos se descartan de forma conservadora. No se activa el motor de incidencias.
