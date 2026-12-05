# Reconciliación histórica sin aviso inicial

Esta función está prevista para vouchers históricos validados antes del autorregistro. No aplica reconciliación ni despliega por sí sola. La migración `20261224000002_shalom_historical_silent_initial.sql` debe estar aplicada y verificada antes de cualquier reconciliación. Revisar la imagen, el ledger, el circuito, la cola, el número de casos y el estado de los mensajes inmediatamente antes de cada operación.

Una guía creada por reconciliación histórica conserva una marca hasta su primera respuesta con estado conocido. Si el primer estado es destino, registra la transición y el evento de aviso omitido sin crear ni enviar la plantilla de llegada. También excluye el recordatorio de 15 días de ese episodio, pues podría dispararse de inmediato para una guía antigua. Las alertas internas y el estado del envío siguen funcionando. Si primero aparece en origen o tránsito, se retira la marca y una llegada posterior sigue el flujo normal de avisos. Los errores y estados desconocidos no consumen la marca. Guías de registro normal no cambian.

La decisión silenciosa se limita al episodio de destino detectado inicialmente; no envía ni cancela mensajes existentes y no intenta determinar si el cliente ya fue avisado por otro canal. Este cambio no recupera ni reenvía una notificación antigua; revisar los casos retenidos por el operador antes de incluirlos. La modificación no altera la cuota, el cron, los flags ni las 18 migraciones Olva aplicadas.

Para permitir una incorporación gradual hay una RPC restringida a `service_role` y validada para supervisor de la cuenta: `reconcile_shalom_historical_selected(p_account, p_actor, p_orders, p_apply, p_now)`. Acepta entre 1 y 5 identificadores de pedido explícitos, sin repetidos. `p_apply=false` es el valor predeterminado y solo clasifica. No acepta una lista implícita de toda la cuenta. Comprueba que los resultados correspondan a los pedidos aprobados antes de aplicar. Reporta por pedido el resultado, documento y guía enmascarada; errores parciales se registran en el resultado y deben revisarse antes de seguir. No copiar identificadores de ejemplo a producción.

```sql
-- Reemplazar los UUID por los valores verificados; primero en transacción de solo lectura.
BEGIN READ ONLY;
SELECT public.reconcile_shalom_historical_selected(
  '<cuenta>'::uuid, '<supervisor>'::uuid, ARRAY['<pedido>'::uuid], false, now()
);
COMMIT;
```

Solo después de revisar la clasificación y los riesgos operativos, usar la misma llamada con `true`. El registro no consulta a Shalom por sí solo: entra al cron y al circuito existentes. Comenzar con un pedido, comprobar su respuesta real, eventos y ausencia de mensajes, y evaluar la capacidad antes de cada lote. Respetar `Retry-After`, la salud del circuito y los límites del proveedor; ante errores o resultados ambiguos detener y revisar. No aplicar masivamente la RPC antigua sin controlar sus candidatos.

Para una reversión de la aplicación, la migración y sus marcas permanecen. Revertir la función que ignora la marca mientras haya registros pendientes podría provocar mensajes no deseados. Cualquier reversión de base de datos necesita un procedimiento específico y revisión de sus efectos.

En producción se reportó aplicada bajo la versión original `20261224000000`. Véase `docs/operations/MIGRATION-COLLISION-20261205.md` antes de planificar migraciones; el renombrado no autoriza a volver a ejecutarla.
