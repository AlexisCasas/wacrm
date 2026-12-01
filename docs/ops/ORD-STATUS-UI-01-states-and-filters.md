# ORD-STATUS-UI-01 - Estados y filtros de Pedidos confirmados

Estado: implementado en rama propia. **No desplegado.** Sin migraciones ni cambios de base de datos. Base: `62973a82` (revisión productiva comprobada el 2026-12-01).

## Qué cambia
- Se quita el selector técnico de entrega («Todos los estados»). Los valores técnicos, su etiqueta en la fila y el parámetro `status` de la API siguen igual.
- El selector «Estado» empieza en **Confirmados** y «Limpiar filtros» vuelve a Confirmados. «Todos» sigue disponible.
- La etiqueta principal muestra el estado calculado, en el listado y en el detalle, en lugar del texto guardado «Pedido confirmado».
- El listado devuelve `ui_status` por fila, calculado con `deriveOrderUiStatus()` (misma precedencia que `public.order_ui_status()`) a partir de `order_logistics` y `order_shipments`, leídos con el cliente del usuario. No se llama a Shalom.

## Estados y colores
| Estado | Regla actual (primera que cumple) | Color |
|---|---|---|
| Finalizado | envío `delivered` (estado logístico o de seguimiento) | Verde esmeralda (relleno) |
| No encontrado | seguimiento `requires_attention` con error de pedido `not_found` u `order_not_available` | Rojo |
| En destino | envío `at_destination` | Turquesa |
| En tránsito | envío `in_transit` | Azul |
| Procesado | envío `at_origin`, o logística `voucher_validated`, `packing` o `ready_for_dispatch` | Ámbar |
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

### BLOCKED - diferencia con lo pedido (pendiente de aprobación, no implementado)
Lo esperado es que el pedido pase a Procesado tras registrar el voucher **y enviar la plantilla de voucher**. Hoy pasa a Procesado **al validar el voucher**, sin envío alguno.

Antes de decidir hay que precisar qué plantilla es «la plantilla de voucher»:
- **(a)** la plantilla «voucher» al cliente. Cambio mínimo: que `order_ui_status` exija además un envío `sent` de tipo `voucher`. Hoy ese envío es opcional y no mueve nada.
- **(b)** la plantilla operativa de embalaje. Cambio mínimo: que Procesado empiece en `ready_for_dispatch` y no en `voucher_validated`.

Ambas requieren migración de funciones usadas también por los **chips y filtros del Inbox**, y harían volver a «Confirmado» pedidos que hoy se ven «Procesados». Mientras no se decida, la etiqueta refleja la regla vigente.

## Auditoría: estados de Shalom
- El estado sale de lo ya sincronizado en `order_shipments`. Normalización existente: `entregado` -> `delivered`; `destino` completo o con fecha -> `at_destination`; `transito` completo -> `in_transit`; `origen` o `registrado` -> `at_origin`.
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
- Cada página añade dos lecturas (`order_logistics`, `order_shipments`).

## No verificado
Navegador y contraste de colores en tema claro; rendimiento con volumen; envío real de plantillas (no se envía nada en pruebas).
