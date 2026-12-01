# VPS-STAB-01 - Propuesta de estabilización previa a nuevos despliegues

Estado: **propuesta para revisión. Nada está programado, probado ni aplicado.** Independiente de ORD-CANCEL-UI-01 (PR #193), que sigue en NO-GO y sin cambios.
Base de código analizada: `62973a82`. Fecha: 2026-12-01.
Este documento no incluye datos de clientes, credenciales ni detalle de infraestructura.

Método: lectura de código y de catálogos, planes de consulta sin ejecutarlos y estadísticas ya acumuladas. No se usó ningún entorno con datos de clientes.

## 1. Listado de conversaciones del Inbox

### Hechos
- El listado pide conversaciones de la cuenta, con contacto y etiquetas, ordenadas por `last_message_at DESC, id`, sin rango explícito (aplica el tope de filas de la API).
- La política de lectura de `conversations` es `is_account_member(account_id) AND conversation_operational_access(account_id, id)`. Ambas funciones son `SECURITY DEFINER`, por lo que no se integran en el plan; la segunda es plpgsql y consulta ajustes, perfil y enrutamiento en cada llamada.
- El plan filtra **todas** las conversaciones de la cuenta con esas funciones y después ordena. Ningún índice cubre `last_message_at`.
- Es la consulta que más tiempo de base consume en la ventana medida, y a veces supera el tiempo máximo de consulta, con error para el usuario. Su coste crece con el número de conversaciones (decenas de miles).
- `messages` y `message_reactions` usan la misma función de acceso en sus políticas.
- La pantalla recarga el listado completo al recuperar el foco **y** al volver a ser visible (dos eventos que pueden dispararse juntos), y al reconectar Realtime. La petición anterior se cancela en el navegador; no está comprobado que la consulta se cancele en la base.
- Observación aparte: el contador global de no leídos lee `conversations` sin orden ni paginación, así que solo suma hasta el tope de filas.

### Correcciones propuestas
**1A. Limitar las recargas (solo cliente).** Agrupar foco y visibilidad en una sola recarga, con un intervalo mínimo (por ejemplo 30 s). La reconexión y el botón de refrescar siguen siendo inmediatos.
- Impacto esperado: menos ejecuciones de la consulta cara. La frecuencia actual de estas recargas no está medida.
- Riesgo: un cambio perdido por Realtime tarda hasta el intervalo en verse.
- Pruebas: temporizadores simulados; foco y visibilidad producen una petición; reconexión inmediata.
- Vuelta atrás: imagen anterior.

**1B. Índice para el orden.** `conversations (account_id, last_message_at DESC, id)`, creado con `CONCURRENTLY` (fuera de transacción).
- Impacto esperado: para quien ve todas las conversaciones, la consulta puede detenerse al completar el tope de filas en vez de evaluar la cuenta entera. Estimación a partir de la proporción de filas, no medida.
- **Limitación:** no basta para el área Logística, que solo ve una pequeña parte; el recorrido seguiría casi completo. Para ella hace falta 1C.
- Riesgo: más coste de escritura y de mantenimiento, porque `last_message_at` cambia con cada mensaje y dejaría de permitir actualizaciones HOT. La creación concurrente consume CPU y puede dejar un índice inválido si falla.
- Pruebas: base sintética con volumen comparable; plan y tiempo antes y después, por rol; coste de actualizar `last_message_at`.
- Vuelta atrás: `DROP INDEX CONCURRENTLY`.

**1C. Política evaluada por conjuntos.** Resolver cuenta, rol y modo de acceso **una vez por consulta** (subconsultas sin correlación) y comprobar la etapa de enrutamiento con un `EXISTS` indexado. Cambiar primero solo las políticas de `conversations`; la función actual se mantiene para las demás.
- Impacto esperado: elimina el coste por fila de las funciones, también para Logística. No medido; es la corrección de mayor ganancia y mayor riesgo.
- **Riesgo alto:** un error expone u oculta conversaciones. Exige revisión de seguridad.
- Pruebas obligatorias: matriz de equivalencia entre política antigua y nueva con rol (supervisor, comercial, logística, sin área) × rol de cuenta (incluido viewer) × interruptor activo/inactivo × etapa (sin fila, comercial, logística, compartida) × otra cuenta, para lectura, actualización y borrado. Cero diferencias.
- Vuelta atrás: `ALTER POLICY` a las expresiones actuales, preparado y ensayado en sintético.

No se propone reducir el número de filas que pide la pantalla: varios filtros se calculan en el navegador sobre lo cargado y cambiarían de comportamiento.

## 2. Estados de pedido del Inbox

### Hechos
- `inbox_conversation_order_states(account, ids)` recorre **todos** los pedidos de la cuenta, busca la conversación de cada uno y solo entonces filtra por los ids pedidos. Las políticas por fila se evalúan en cada tabla unida.
- Por eso pedir una conversación cuesta casi lo mismo que pedir quinientas (lotes de 500), y el coste crecerá con el número de pedidos.
- La pantalla la llama al cargar conversaciones nuevas y al cambiar logística, envíos o pagos; no hace sondeo.

### Corrección propuesta
Cuando se pasan ids, partir de esas conversaciones (conversación → contacto → pedidos), conservando la regla del pedido representativo y la rama de pedidos sin contacto. Sin ids, mantener el camino actual.
- Impacto esperado: coste proporcional a lo pedido. No medido.
- Riesgo: cambiar qué pedido representa a una conversación; esta función también alimenta los filtros del Inbox.
- Pruebas: equivalencia fila a fila entre función antigua y nueva en datos sintéticos con varios pedidos por contacto, pedidos sin contacto, finalizados, otra cuenta y rol sin acceso.
- Vuelta atrás: `CREATE OR REPLACE` con el texto actual.

## 3. Realtime

### Hechos
- Segundo o tercer consumidor de tiempo de base según la ventana; su sondeo es continuo y cada llamada es corta.
- Ranuras de replicación sin retraso.
- El Inbox se suscribe a todos los cambios de `messages` y `conversations` sin filtro; cada cambio se autoriza por suscriptor con las políticas anteriores. Otras pantallas abren canales propios.

### Propuesta
No cambiar nada todavía. Medir después de 1B/1C (que abaratan la autorización): llamadas por segundo, tiempo medio y suscripciones por pestaña. Si sigue pesando, evaluar filtros por cuenta en las suscripciones y consolidar canales.
Riesgo de actuar sin medir: perder eventos en pantalla.

## 4. Errores 502 del webhook

### Hechos
- Errores 502 esporádicos en peticiones POST: el proxy recibe la conexión cerrada por la aplicación. Los revisados son todos POST.
- La aplicación no define `KEEP_ALIVE_TIMEOUT`; Node cierra conexiones inactivas a los 5 s por defecto. El proxy no define su transporte, y su valor documentado por defecto para mantenerlas es mucho mayor.

### Hipótesis (no confirmada)
El proxy reutiliza una conexión justo cuando la aplicación la cierra. Un GET se reintenta; un POST no.
En contra o sin explicar: algún caso tardó segundos; no se comprobó si el proveedor reentregó esos eventos.
Otras causas por descartar: bloqueo del bucle de eventos bajo CPU saturada, presión de memoria, cierre por errores de la aplicación.

### Paso previo obligatorio: confirmar o refutar
En un runner desechable: proxy de la misma versión delante de un servidor Node 20 con la salida de Next, POST espaciados alrededor de 5 s, muchas repeticiones.
- Confirmada: aparecen 502 con el valor por defecto y desaparecen al subirlo.
- Refutada: no se reproducen; no aplicar el cambio como solución y añadir registro de causa.

### Corrección propuesta (solo si se confirma)
`KEEP_ALIVE_TIMEOUT` en la aplicación por encima del tiempo de inactividad del proxy (por ejemplo 125000 ms).
- Preferida frente a tocar el proxy, que es compartido.
- Riesgo: más conexiones inactivas abiertas. Verificar también el límite de cabeceras de Node.
- Requiere recrear el contenedor de la aplicación (con el despliegue sin corte habitual).
- Vuelta atrás: quitar la variable y recrear.

## 5. Complementos de plataforma (requieren decisión aparte)
- Registrar en la base los errores de consulta: hoy no quedan, lo que impide diagnosticar los tiempos agotados. Riesgo: volumen de logs.
- Revisar la memoria asignada a la base (parece baja para la máquina). Requiere reinicio y ventana.
- Consultar al proveedor por la CPU robada. Ningún cambio de código la corrige.

## 6. Prioridad
| Orden | Trabajo | Valor | Riesgo | Toca producción |
|---|---|---|---|---|
| P1 | 4. Reproducir y, si se confirma, corregir los 502 | Posible pérdida o retraso de mensajes entrantes | Bajo | Recrear la aplicación |
| P2 | 1A. Limitar recargas | Alivio rápido | Bajo | Nueva imagen |
| P3 | 1B. Índice | Alto para quien ve todo | Medio | Migración concurrente |
| P4 | 2. Estados de pedido | Medio-alto | Medio | Migración |
| P5 | 1C. Política por conjuntos | El mayor | **Alto** | Migración con revisión de seguridad |
| P6 | 3. Realtime | Por medir | - | - |

Cada punto es un PR propio, sin mezclar con ORD-CANCEL-UI-01. Sin respaldo nuevo por ahora (decisión del Product Owner): por eso cada corrección debe ser reversible sin restaurar datos, y las descritas no modifican datos existentes.

## 7. Criterios de aceptación
Antes de programar cada punto: línea base registrada con el mismo método con el que se medirá después.

| Punto | En pruebas sintéticas | En producción (tras autorización) |
|---|---|---|
| P1 | Reproducción antes; 0 errores en 10 000 POST después | 0 errores 502 del webhook de este tipo durante 72 h |
| P2 | Una sola recarga por regreso a la pestaña | Menos llamadas al listado por usuario activo |
| P3 | Con decenas de miles de conversaciones, p95 < 1 s para quien ve todo; actualización de `last_message_at` sin degradación relevante (< 20 %) | Media < 800 ms para esos usuarios |
| P4 | Equivalencia total; coste de pedir 500 ids independiente del total de pedidos | Media < 100 ms |
| P5 | Matriz de equivalencia sin diferencias; p95 < 1 s también para Logística; revisión de seguridad aprobada | Sin errores por tiempo agotado en el listado durante 24 h |
| Global | - | Gate de capacidad en verde tres veces seguidas; sin reinicios; sin errores nuevos |

Los umbrales son propuestos y deben aprobarse.

## 8. Decisiones pendientes
1. Aprobar la prioridad y los umbrales.
2. Autorizar la reproducción sintética del punto 4 y la base sintética de volumen.
3. Decidir si ORD-CANCEL-UI-01 espera a P1-P3 o solo a que el gate de capacidad pase.
