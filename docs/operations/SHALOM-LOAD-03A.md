# SHALOM-LOAD-03A — anticipación conservadora de requiere atención

Base: FIN-FIX-02 PR #346, commit decde074 (20 workflows exitosos, sin despliegue). PR apilado para revisión, no fusionar todavía.

- Se mantiene la política heredada de 24 horas (configurable) y su semántica. Solo se añade una vía anticipada ante not_found actual, siete respuestas previas aplicadas y consecutivas not_found, misma cuenta/pedido/versión, dentro de la ventana de fallos vigente, con al menos 12 horas entre la primera del tramo y la actual.
- Las respuestas técnicas y degraded_order no disparan esta vía y rompen la racha si fueron aplicadas. No se declara guía eliminada, entregada ni cancelada. Se usa la transición existente requires_attention, sin consultas programadas y con historial.
- La evidencia se obtiene del historial existente, limitada a siete filas; sin datos nuevos en producción, sin migración ni llamada adicional a Shalom. Si falta evidencia o falla la lectura se conserva el comportamiento anterior. El RPC de aplicación conserva el fencing de claim y versión.
- La ventana de fallo se reinicia con refresco/corrección según el contrato existente. La política nueva no cambia el refresco, el autorregistro, el circuito, los mensajes ni los pagos.
- Umbrales provisionales: muestra de 17 días, ahorro estimado de 0,7%, sin prueba de efecto sobre CPU/VPS. Validar con datos sintéticos y revisión de cola posterior a eventual despliegue autorizado.
- Pendiente SHALOM-LOAD-03B: persistir código seguro del proveedor y medir atraso, reforzar refresco/autorregistro de cerrados con pruebas de concurrencia; revisión de semántica de API con proveedor. No se declara LOAD-03 completo por 03A.
