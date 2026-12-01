# ORD-STATUS-UI-01 - Estados y filtros de Pedidos confirmados

Estado: implementado. **No desplegado.** La opción B añade la migración `20261207000002` (solo funciones de lectura). Base: `62973a82` (revisión productiva comprobada el 2026-12-01).

## Qué cambia
- Se quita el selector técnico de entrega («Todos los estados»). Los valores técnicos, su etiqueta en la fila y el parámetro `status` de la API siguen igual.
- El selector «Estado» empieza en **Confirmados** y «Limpiar filtros» vuelve a Confirmados. «Todos» sigue disponible.
- La etiqueta principal muestra el estado calculado, en el listado y en el detalle, en lugar del texto guardado «Pedido confirmado».
- El listado devuelve `ui_status` por fila, calculado por `public.order_ui_states()` con el cliente del usuario. No se llama a Shalom.

## Estados y colores
| Estado | Regla actual (primera que cumple) | Color |
|---|---|---|
| Finalizado | envío `delivered` (estado logístico o de seguimiento) | Verde esmeralda (relleno) |
| No encontrado | seguimiento `requires_attention` con error de pedido `not_found` u `order_not_available` | Rojo |
| En destino | envío `at_destination` | Turquesa |
| En tránsito | envío `in_transit` | Azul |
| Procesado | logística `voucher_validated` / `packing` / `ready_for_dispatch` **con la plantilla de voucher enviada** | Ámbar |
| Confirmado | cualquier otro caso | Verde |

Si la lectura falla, no se muestra estado: nunca se supone «Confirmado».

## Auditoría: del voucher a «Procesado»
| Paso | Efecto sobre `order_logistics.status` | Estado que ve el usuario |
|---|---|---|
| Subir voucher | `pending_voucher` | Confirmado |
| Una persona **valida** el voucher | `voucher_validated` | **Procesado** |
| Enviar al cliente la plantilla «voucher» (plantillas al cliente) | **ninguno**: la migración declara que esos envíos no deben mover el estado | sin cambio |
| Iniciar embalaje | `packing` | Procesado |
| Enviar la plantilla operativa de embalaje con evidencia (envío confirmado) | `ready_for_dispatch` | Procesado |
| Registrar la guía (exige `ready_for_dispatch`) | se crea el envío | Según Shalom |
| Aviso con el PDF del voucher Shalom (manual, requiere guía) | ninguno | sin cambio |

### Regla aprobada (opción B, 2026-12-01) e implementada
Por el eje de logística un pedido es **Procesado** solo si se cumplen las dos:
1. su voucher actual está validado (`order_logistics.voucher_document_id` apunta a un voucher `validated`), y
2. la plantilla de voucher al cliente («Enviar voucher», `order_customer_template_dispatches`, `kind = 'voucher'`) consta como enviada **para ese mismo documento**.

Es la plantilla elegida porque es la única de voucher que se envía antes de la guía y queda registrada por pedido: la de embalaje no es de voucher y el aviso con el PDF de Shalom exige una guía ya registrada.

| Estado del envío | ¿Cuenta? |
|---|---|
| `claimed`, `sending` (en curso) | No |
| `failed` | No (se puede reintentar; el reintento usa el mismo registro) |
| `uncertain` | No, hasta que una persona lo resuelva |
| `sent` (aceptado por WhatsApp y guardado, o confirmado por una persona) | Sí |
| `sent` con el mensaje luego informado `failed` | No |
| Enviado para un voucher reemplazado | No: el nuevo necesita su envío |

- El orden de los hechos no importa en el cálculo. La función de envío exige hoy un voucher validado, así que en la práctica se valida y luego se envía.
- Una sola fuente: `order_state_logistics()` aplica la regla y la usan el filtro, las etiquetas (`order_ui_states()`) y el Inbox. `deriveOrderUiStatus()` la refleja en TypeScript.
- **Regla definitiva (2026-12-01):** el `at_origin` del transportista ya no hace Procesado por sí solo. En tránsito, En destino, No encontrado y Finalizado conservan precedencia y reglas.
- Shalom: sus indicadores `registrado` y `origen` se traducen ambos como `at_origin` (`mapShalomStatus`, sin cambios). La fila sigue mostrando «En origen», o «Esperando la primera consulta» antes de la primera respuesta, en su indicador independiente; «Guía registrada» es el aviso y el evento del historial.
- No se escribe, rellena ni envía nada. Los estados logísticos reales (`packing`, `ready_for_dispatch`) no cambian: solo la etiqueta.

### Impacto sobre pedidos existentes
Conteo de solo lectura en producción el 2026-12-01 (6 pedidos con logística o envío): **4 pasarían de Procesado a Confirmado** (2 en `voucher_validated`, 2 en `packing`); 1 en `packing` con envío sigue Procesado; 1 sigue «No encontrado». Los demás pedidos no cambian. La cifra puede variar hasta el despliegue.
- Un pedido vuelve a Procesado enviando la plantilla por el botón existente. **Eso envía un mensaje real al cliente**: no hacerlo en bloque ni solo para corregir la etiqueta.
- La plantilla exige DNI, número y código de Shalom revisados en el voucher, saldo disponible y plantilla aprobada. Un pedido que no los tenga no llegará a Procesado por logística (solo por el transportista).
- Una cuenta sin esa plantilla configurada nunca llega a Procesado por logística.
- Vuelta atrás: la aplicación anterior seguiría usando la regla nueva en filtros e Inbox; para volver del todo, `docs/ops/sql/restore-order-state-read-models.sql` con autorización.

## Auditoría: estados de Shalom
- El estado sale de lo ya sincronizado en `order_shipments`. Normalización existente: `entregado` -> `delivered`; `destino` completo o con fecha -> `at_destination`; `transito` completo -> `in_transit`; `origen` o `registrado` -> `at_origin` (que ya no cuenta como Procesado).
- Una guía registrada sin respuesta todavía no cambia el estado: se usa el de logística.
- `not_found` requiere que el error sea del pedido; un fallo de integración o credenciales no marca «No encontrado».
- Los pagos, la entrega marcada a mano y la **anulación** no intervienen en la función de estado: un pedido anulado conserva su estado logístico (por ejemplo «Confirmado»). El detalle sigue mostrando la anulación. No se cambia.
- No se modifica webhook, sondeo ni integración.

## Consecuencias del filtro por defecto, y cómo se tratan
| Situación | Tratamiento |
|---|---|
| Se valida un voucher con el detalle abierto: el pedido deja de estar en Confirmados | El detalle sigue abierto sobre el mismo pedido, con su estado nuevo; la fila sale de la vista. Una búsqueda o cambio de filtro lo cierra, como antes |
| «En abandono» (pedidos en destino) quedaría vacío | Si el filtro está en el valor por defecto, al activarlo pasa a «Todos» y al desactivarlo vuelve a Confirmados. Un estado elegido por el usuario se respeta |
| Alerta «En destino» con enlace `?order=` no encontraría el pedido | El enlace abre la vista con todos los estados |
| Una acción logística o de envío cambia el estado | El listado se vuelve a leer sin vaciar la pantalla, en cualquier vista (antes solo con filtro de Estado). Se conserva la primera página, igual que antes al recargar |

## Observaciones sin cambiar
- Las tarjetas de resumen se calculan sobre lo cargado: ahora, por defecto, solo Confirmados.
- La vista inicial usa la función de lectura por estado (una petición RPC) en vez de la consulta directa. En las estadísticas de producción es bastante más lenta (decenas a cientos de ms frente a ~1 ms, con muy pocas muestras) y las peticiones RPC no se reintentan solas ante un 503. Debe medirse antes de desplegar.
- Cada página añade una llamada (`order_ui_states`).

## No verificado
Navegador y contraste de colores en tema claro; rendimiento con volumen; envío real de plantillas (no se envía nada en pruebas).
