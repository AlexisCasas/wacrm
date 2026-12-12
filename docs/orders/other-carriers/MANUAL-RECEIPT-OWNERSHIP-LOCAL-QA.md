# Otras agencias — integridad documento/cuenta/pedido

**Estado:** migración 20261222000013 publicada en GitHub. SQL NO ejecutado, QA local pendiente. Sin cambios en producción.

## Hallazgo y corrección
Los servicios RPC ya verifican que una boleta sea del pedido y de la cuenta. Sin embargo, en las tablas `order_manual_carrier_packaging` y `order_manual_carrier_receipt_dispatches` la referencia a la boleta dependía del identificador UUID solamente. La migración 00013 hace cumplir esta misma regla de negocio directamente mediante claves foráneas compuestas (document_id, account_id, order_id). La migración no cambia los flujos Shalom.

## Pruebas PostgreSQL local obligatorias
1. Aplicar migraciones previas 00000..00012 en orden y después 00013, con roles ficticios y DB sin conectividad externa.
2. Registrar documento manual de cuenta A/pedido A. Asociarlo al embalaje del mismo pedido: PASS esperado.
3. Intentar asociar ese UUID a cuenta A/pedido B mediante SQL privilegiado: violación FK esperada.
4. Intentar asociarlo a cuenta B/pedido C: violación FK esperada.
5. Repetir ambos escenarios en el ledger de envíos de boletas: violación FK esperada.
6. Validar que una reserva del mismo documento, cuenta y pedido funciona y que los índices previos de idempotencia siguen protegiendo duplicados.
7. Comprobar impacto de filas existentes (deberían ser cero en un QA nuevo); si las hay, consultar inconsistencias antes de ejecutar la migración. No forzar ni eliminar datos.
8. Revisar que no se cambió `order_documents` ni `order_shipments` de Shalom; regresión de vouchers/pagos/OCR y guías.
9. Ejecutar transacciones de rollback bajo base local ficticia y registrar resultados.

## Criterio de aprobación
La migración debe aplicarse sin errores y las asociaciones cruzadas deben fallar al nivel SQL, no solo por autorización HTTP. Hasta obtener evidencia, el estado es NO-GO.
