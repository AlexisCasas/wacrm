# ORD-CANCEL-UI-01 - Comportamiento de los pedidos quitados de la lista

Estado: implementado en PR #193. **No desplegado.** Producción no tiene la tabla ni la función nueva.

## Qué es
«Quitar de la lista» guarda una fila en `confirmed_order_list_exclusions` (cuenta, pedido, quién, cuándo). **No anula el pedido**: no cambia pedido, líneas, pagos, saldo, logística, Shalom, conversación, contacto ni mensajes, y no envía nada. Afecta a todos los usuarios de la cuenta y no afecta a otras cuentas. Repetirlo no cambia la primera fila.

Pueden hacerlo `supervisor` y `logistics` con rol de cuenta `agent` o superior. No se exige que el pedido esté pagado, entregado ni cerrado.

## Qué deja de mostrarlo
Solo el listado de Pedidos confirmados: sin filtros, con búsqueda (texto o id), Entrega, Estado y Cobranza, y por tanto sus tarjetas de resumen.

## Qué sigue igual (y sigue contándolo)
- Inbox: totales, chips y filtros por Estado / Cobranza.
- Carga masiva de vouchers y su asociación a pedidos.
- Seguimiento Shalom, tareas programadas y notificaciones «En destino» (se siguen generando).
- Exportaciones, historial del contacto e integraciones.

## Operación de un pedido quitado
La pantalla Inbox > Logística solo sirve si el usuario tiene área `logistics` o `supervisor`, puede ver la conversación, el pedido guarda esa conversación (`conversation_id`) y tiene registro de cobranza.

| Operación | Desde Inbox > Logística | Solo estaba en el panel de la lista |
|---|---|---|
| Ver total, pagado, saldo | Sí | |
| Editar datos y productos del pedido | Sí | |
| Registrar y confirmar un pago nuevo | Sí | |
| Voucher, embalaje, evidencia, plantillas | Sí | |
| Tracking Shalom | Sí | |
| Ver el historial de pagos y sus comprobantes | | Sí |
| Confirmar o rechazar un pago ya registrado y pendiente | | Sí |
| Anular o corregir un pago | | Sí |
| Corregir el total de un pedido | | Sí |

**Un pedido sin conversación asociada no queda gestionable desde ninguna pantalla** (salvo la carga masiva de vouchers).

Recomendación operativa: no quitar un pedido con saldo, pagos pendientes de revisar o envío en curso. La aplicación **no lo impide** (sería una regla comercial nueva, fuera del alcance aprobado).

## Alertas que apuntan a un pedido quitado
- Notificación «En destino» sin conversación: abre `/confirmed-orders?order=<id>`. La pantalla recorre las páginas hasta el final (una petición por cada 25 pedidos) y no abre nada. No hay error ni aviso al usuario.
- Contador «En abandono (n)»: sigue incluyendo el pedido. Al activar el filtro la lista puede mostrar menos filas que `n`, o ninguna.

Es el mismo comportamiento que ya tienen los pedidos anteriores al corte histórico.

## «Anular pedido»
Se retiró el botón y su formulario. La interfaz ya no ofrece ninguna forma de anular. La acción `cancel_order` de la API, la función `cancel_order_confirmation` y la vista de anulaciones existentes no cambian.

## Recuperación (limitaciones)
- No hay «deshacer», lista de ocultos ni pantalla de restauración.
- El rol `service_role` solo puede leer e insertar: restaurar exige SQL con un rol propietario de la base de datos, es decir una operación en producción con autorización expresa.
- Para volver a mostrar un pedido (verificar antes los dos identificadores):

```sql
delete from public.confirmed_order_list_exclusions
 where account_id = '<cuenta>' and order_id = '<pedido>';
```

- Borrar la fila elimina también el registro de quién lo quitó y cuándo. Anótelo antes.

## Despliegue y vuelta atrás
- La migración `20261207000001` se aplica **antes** que la aplicación. Sin ella el listado responde error.
- Si se vuelve a la aplicación anterior (`62973a82`) dejando la migración: el listado sin filtro de Estado vuelve a mostrar los quitados, pero con filtro de Estado seguirán ocultos. Para eliminar esa diferencia, volver a crear `confirmed_orders_by_ui_status` con el texto de `20261206000002_order_state_filters.sql` (solo esa función). La tabla puede quedarse.

## No verificado
- Navegador y diseño visual (ancho de la columna Acción, pantallas pequeñas).
- QA en VPS: no hay un entorno aislado seguro.
- Rendimiento con volumen real.
- Escrituras de Shalom y de pagos sobre un pedido quitado: no se ejercitan; esos servicios no leen la tabla nueva.
