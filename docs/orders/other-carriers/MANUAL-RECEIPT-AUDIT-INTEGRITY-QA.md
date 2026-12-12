# WACRM — Otras agencias: integridad de auditoría de boletas

**Estado:** migración 00014 en GitHub. Ninguna migración aplicada; no hay QA PostgreSQL ejecutado ni autorización para producción.

## Riesgo y alcance
Los eventos de conciliación, interrupción y cancelación guardan cuenta, pedido y dispatch. Su FK anterior referenciaba solo `dispatch_id`: bajo escritura privilegiada, un evento podría indicar una cuenta/pedido diferente al envío asociado. La migración introduce índice único compuesto en la tabla manual de envíos y tres FK compuestas (dispatch_id, account_id, order_id). No modifica datos existentes, tablas Shalom, OCR, vouchers, pagos ni servicios de WhatsApp.

## Criterios de QA local
1. Levantar PostgreSQL/Supabase local aislado con datos completamente sintéticos; aplicar migraciones manuales 00000..00014 en secuencia.
2. Registrar envío ficticio para cuenta A / pedido X y generar resolución, interrupción o cancelación de prueba de la misma cuenta y pedido (en estados válidos); debe pasar.
3. Intentar insertar cada uno de los tres eventos con `dispatch_id` de A/X, pero `account_id` o `order_id` de otro pedido/cuenta por SQL privilegiado. Debe fallar por FK.
4. Verificar todas las FK nuevas con `pg_constraint`, un índice compuesto válido, políticas RLS y permisos SELECT/INSERT del esquema.
5. Confirmar que no existan filas incoherentes antes de agregar constraints; si las hubiera, detener migración y revisar, no borrar datos.
6. Ejecutar tests de concurrencia y revertir sobre entorno local de pruebas; verificar eventos idempotentes.
7. Reconfirmar invariancia de Shalom: sin modificación de `order_shipments`, `order_documents`, `order_template_dispatches` ni estados/pagos.
8. Ejecutar typecheck, lint y tests del código en rama antes de declarar PASS.

**Regla:** ningún GO hasta que las pruebas SQL se ejecuten y se documente su salida. No cambiar flags ni producción.
