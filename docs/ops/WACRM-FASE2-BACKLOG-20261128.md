# WACRM — Backlog Fase 2

**Fecha de corte:** 2026-11-28  
**Base productiva al documentar:** `6a1ba63366e1c88156441c96db74c6144594e77c`  
**Propósito:** mantener una fuente única de seguimiento de los 13 requerimientos de Fase 2 y registrar el orden acordado de trabajo.

## Estado general

- Hechos: **6/13**
- Parciales: **7/13**
- Pendientes: **0/13**

> Estos estados reflejan el control funcional declarado del entregable. No sustituyen validación técnica, QA ni evidencia de producción.

## Requerimientos

| ID | Requerimiento | Estado |
|---|---|---|
| 01 | Estados logísticos | Parcial |
| 02 | Dos plantillas WhatsApp | Parcial |
| 03 | Validación del voucher Shalom | Pendiente |
| 04 | Panel de edición junto al chat | Hecho |
| 05 | Simplificación de campos | Hecho |
| 06 | Adelantos y saldo automático | Hecho |
| 07 | Accesorios y comisiones | Parcial |
| 08 | Filtros para cobranza | Hecho |
| 09 | Notificaciones Shalom | Activo — activación PASS, pendiente observar uso real |
| 10 | Eliminar campos innecesarios | Hecho |
| 11 | Fotografías y evidencias | Implementado — falta QA real con orden segura |
| 12 | Orden de mensajes | Hecho |
| 13 | Carga progresiva de pedidos | Parcial |

## Orden acordado para continuar

### Próximo
**01 — Estados logísticos**

02 — Dos plantillas WhatsApp ya está desplegado en producción con commit `2242fc4d60a66bc7eba2fa95f6df9e24db7fbb39` e imagen `wacrm-app:customer-templates-2242fc4d`. Falta únicamente QA funcional real de los dos botones antes de marcarlo como Hecho.

03 — Validación del voucher Shalom queda postergado por decisión de producto y pasa a Pendiente. El siguiente frente activo es 09 — Notificaciones Shalom.

### Cerrado recientemente
**08 — Filtros para cobranza**

Desplegado en producción con commit `0c4e88bb0d52eac69a944a38c3d662f97d2425c4` e imagen `wacrm-app:cobranza-filters-0c4e88bb`.

Incluye:
- Todos
- Con saldo
- Sin pagar
- Pago parcial
- Pagado

Deploy validado con health/readiness/Caddy/crons/webhooks sin observaciones.

Estado técnico actual: migración renumerada a `20261205000008`, ledger independiente, idempotencia reforzada, PDF→imagen con Poppler, permisos restringidos a Logística/Supervisor y rama V2 basada en la producción actual. Pendiente auditoría final, aprobación/configuración de las plantillas en Meta y deploy controlado.

## Parciales a cerrar después

Orden tentativo:

1. 11 — Fotografías y evidencias
2. 13 — Carga progresiva de pedidos
3. 07 — Accesorios y comisiones
4. 01 — Estados logísticos
5. 09 — Notificaciones Shalom (implementado, falta configuración/cutover)
6. 03 — Validación del voucher Shalom (postergado)

El orden puede cambiar por dependencias o feedback operativo.

## Reglas de trabajo

- Partir siempre de la versión productiva vigente, no de `main` si está desalineado.
- Auditar antes de modificar.
- Mantener cambios acotados por requerimiento.
- Añadir tests permanentes para cada corrección.
- No mezclar cambios de DB, infraestructura o integraciones si no son necesarios para el requerimiento.
- Validar candidate, build, dry-run y rollback antes de cualquier deploy.
- Actualizar este documento cuando cambie el estado de un requerimiento.

## Siguiente acción

Completar auditoría técnica de **02 — Dos plantillas WhatsApp** sobre la rama:

`feat/order-summary-voucher-templates-v2-20261128`

Validar:
- migration `20261205000008`;
- seguridad/RLS/permisos;
- idempotencia y estados uncertain;
- PDF→imagen en el contenedor real;
- tests/typecheck/lint/build;
- configuración y aprobación Meta de `resumen_pedido_confirmado` y `voucher_pedido_validado`;
- candidate, dry-run y deploy.

## Decisión registrada

**12 — Orden de mensajes** se marca como **Hecho** por decisión del producto. No se abrirá un nuevo desarrollo para este punto salvo que aparezca evidencia funcional nueva.


## Producción — Cobranza

- Commit: `0c4e88bb0d52eac69a944a38c3d662f97d2425c4`
- Imagen: `wacrm-app:cobranza-filters-0c4e88bb`
- Estado: DEPLOY PASS
- Cutover: 2026-11-28 16:45 UTC
- Reinicios: 0
- Caddy: PASS
- 502 post-cutover: 0
- Crons: 0 respuestas no-200
- Webhooks: 959 procesados, 0 atascados
- Migrations: ninguna
- QA visual autenticado: pendiente por falta de sesión segura; lógica cubierta por tests automatizados.

Limitación conocida: solo los pedidos con fila en `order_financials` participan en los filtros financieros; pedidos históricos previos a `balance_trusted_since` aparecen solo en "Todos".


## Auditoría producción — 09 Notificaciones Shalom

Resultado: **IMPLEMENTADO, FALTA CONFIGURACIÓN**

Producción auditada:
- commit: `2242fc4d60a66bc7eba2fa95f6df9e24db7fbb39`
- image: `wacrm-app:customer-templates-2242fc4d`
- health: healthy, 0 reinicios

Confirmado en producción:
- tracking Shalom implementado;
- cron instalado cada 15 minutos;
- provider real `shalom_http` configurado;
- alerta interna día 15 implementada;
- WhatsApp día 15 implementado;
- aviso inmediato al llegar a destino implementado;
- abandono día 20 implementado;
- retry / uncertain / resolve implementado;
- UI desplegada;
- RLS, leases e idempotencia presentes.

Estado operativo:
- `shalom_tracking_enabled = true`;
- `SHALOM_TRACKING_ENABLED = true`;
- `destination_customer_message_enabled = false`;
- `SHALOM_CUSTOMER_MESSAGES_ENABLED = false`;
- plantillas Meta APPROVED:
  - `pedido_llegada_destino`
  - `recordatorio_recojo_pedido`
  - `voucher_envio_shalom`
  - `pedido_llegada_destino_saldo`

Evidencia real:
- 377/377 ejecuciones recientes del cron en HTTP 200;
- 1 shipment real registrado;
- 9 polls reales, todos 404/not_found;
- 0 alertas;
- 0 mensajes de llegada;
- 0 mensajes día 15;
- 0 mensajes de voucher Shalom.

Pendiente real para cerrar 09:
1. validar provider con una guía real válida;
2. ejecutar QA controlado del aviso de llegada;
3. habilitar `SHALOM_CUSTOMER_MESSAGES_ENABLED`;
4. habilitar `destination_customer_message_enabled` para InkaClick;
5. confirmar que InkaClick no duplique polling/notificaciones;
6. después del QA exitoso, ejecutar cutover operativo y apagar jobs equivalentes de InkaClick.

No se requiere desarrollo adicional de código.


## Bloqueo de activación Shalom — provider 404

Precheck de activación del punto 09:

Resultado: **BLOCKED — PROVIDER ERROR**

Producción:
- commit: `2242fc4d60a66bc7eba2fa95f6df9e24db7fbb39`
- image: `wacrm-app:customer-templates-2242fc4d`

Hallazgo:
- provider resuelto: `shalom_http`;
- cron y flags de tracking activos;
- única guía registrada acumulaba 9 polls `404 not_found`;
- se corrigió el identificador consultado usando el número de 9 dígitos del voucher validado;
- una consulta read-only adicional también devolvió `404 not_found`;
- total observado: 10 respuestas 404, 0 respuestas 200, ninguna guía real validada con éxito.

Mensajes permanecen apagados:
- `SHALOM_CUSTOMER_MESSAGES_ENABLED=false`
- `destination_customer_message_enabled=false`

No activar mensajes ni hacer cutover con InkaClick hasta demostrar al menos una guía válida con respuesta 200/estado normalizado.

Siguiente diagnóstico:
1. probar de forma read-only 1–3 guías reales adicionales con número/código exactos;
2. comparar el contrato usado por WACRM con el contrato que usa InkaClick o con el dueño del servicio intermedio;
3. verificar allowlist/IP, formato de identificadores y semántica de `not_found`;
4. si todas fallan, clasificar como problema del provider/configuración, no de notificaciones.


## Diagnóstico provider Shalom — provider OK

Resultado posterior al bloqueo 404: **PROVIDER OK — AT LEAST ONE GUIDE RETURNS 200**

Pruebas read-only:
- `13ce7d18`: 404 / not_found
- `aa26b25e`: 200 / delivered
- `4a1efb8a`: 200 / in_transit
- referencia `7fc944b6`: 404 / not_found

Conclusiones:
- `shalom_http` funciona;
- credenciales funcionan;
- red/IP funcionan;
- no hay evidencia de bloqueo por allowlist;
- los 404 son específicos de ciertas guías, no del provider completo;
- no se requiere cambio de código ni configuración del provider.

Bloqueo operativo actual para cerrar 09:
- el flujo productivo solo permite registrar guía cuando el pedido está en `ready_for_dispatch`;
- las dos guías que responden 200 pertenecen a pedidos en `voucher_validated` y `packing`;
- el único `ready_for_dispatch` probado devuelve 404.

Decisión:
- no alterar artificialmente estados logísticos de pedidos reales solo para QA;
- esperar/usar un pedido que llegue naturalmente a `ready_for_dispatch` y cuya guía responda 200;
- mantener apagados `SHALOM_CUSTOMER_MESSAGES_ENABLED` y `destination_customer_message_enabled` hasta completar ese QA;
- después realizar activación controlada y cutover con InkaClick.


## Activación 09 + auditoría 11

### 09 — Notificaciones Shalom

Resultado: **ACTIVATION PASS**

- `SHALOM_CUSTOMER_MESSAGES_ENABLED=true`
- `destination_customer_message_enabled=true` solo para InkaClick
- misma imagen y mismo commit productivo
- cron posterior a la activación: HTTP 200
- provider: `shalom_http`
- 0 mensajes retroactivos
- 0 cambios inesperados en shipments
- 0 alertas nuevas
- 0 WhatsApp enviados durante la activación

Estado: **Activo**, pendiente únicamente observar el primer caso real de llegada a destino.

### 11 — Fotografías y evidencias

Resultado: **READY FOR QA — NEED SAFE TEST ORDER**

Confirmado:
- upload, chat-media, preview, reemplazo, historial, idempotencia e integración con Embalaje implementados;
- bucket privado y permisos correctos;
- 2 evidencias reales de upload;
- 1 dispatch real sent;
- 0 evidencia desde chat;
- 0 reemplazos;
- 0 failed / uncertain;
- 95 tests PASS.

Pendiente:
- QA funcional con una orden propia/de prueba en `packing`;
- no usar pedidos reales de clientes para completar este QA.

### Siguiente frente activo

**13 — Carga progresiva de pedidos**


## Frente activo — 01 Estados logísticos

Revisión inicial del código productivo:

Estados visibles de `order_logistics.status`:
- `pending_voucher`
- `voucher_validated`
- `packing`
- `ready_for_dispatch`

Transiciones principales:
- voucher validado -> `voucher_validated`
- iniciar embalaje -> `packing`
- envío de plantilla de embalaje confirmado -> `ready_for_dispatch`

Estados técnicos de OCR, asociación, dispatch y tracking Shalom permanecen separados y no deben mezclarse con el estado logístico principal.

Objetivo de la auditoría:
- confirmar si estos estados cubren la operación real;
- detectar transiciones faltantes o estados ambiguos;
- revisar consistencia entre UI, BD y reglas de negocio;
- evitar agregar estados innecesarios si el flujo actual ya cubre la operación.


## Auditoría inicial — 01 Estados logísticos

Referencia funcional esperada: la lista de pedidos debe mostrar el estado operativo de cada pedido y permitir filtrar por esos mismos estados.

### Lo que ya existe en producción

En cada fila de Pedidos confirmados:
- `OrderStatusBadge` muestra el estado base del pedido;
- `DerivedLogisticsIndicator` muestra el estado logístico derivado:
  - voucher/embalaje cuando todavía no existe shipment;
  - En origen / En tránsito / En destino / Entregado cuando existe shipment Shalom;
  - alerta día 15 / abandono / requiere atención cuando aplica.

### Gap encontrado

El selector actual `Todos los estados` de Pedidos confirmados NO filtra por esos estados logísticos.

Actualmente usa `DELIVERY_STATUSES`:
- held
- pending
- sending
- sent
- acknowledged
- failed
- dead

Estos son estados técnicos de integración de `order_confirmations.delivery_status`, no los estados operativos/logísticos visibles en la fila.

Por tanto, la experiencia actual no replica completamente la referencia funcional de filtrar por estados como Confirmado / Procesado / En tránsito / En destino / No encontrado / Finalizado.

### Conclusión

**01 — PARCIAL: HAY GAP FUNCIONAL REAL**

No falta visualización del estado por pedido; falta alinear el filtro de estado con el estado operativo/logístico que el usuario ve en cada fila.

Antes de implementar, definir el mapping exacto de estados de negocio para evitar inventar equivalencias.


## Decisión funcional — filtros de estados logísticos

Para el punto **01 — Estados logísticos**, el nuevo filtro debe replicar exactamente la referencia funcional proporcionada por el usuario.

Opciones requeridas:
- Todos
- Confirmado
- Procesados
- En tránsito
- En destino
- No encontrado en Shalom
- Finalizado

El objetivo es que el usuario pueda filtrar la lista de Pedidos confirmados por estos estados de negocio, manteniendo alineado el filtro con el estado visible de cada pedido.

No usar como opciones visibles los estados técnicos actuales de integración:
- held
- pending
- sending
- sent
- acknowledged
- failed
- dead

Pendiente técnico antes de implementar:
- definir el mapping exacto de cada estado visible contra order_confirmations / order_logistics / order_shipments;
- asegurar que un pedido tenga una clasificación determinística;
- mantener paginación y rendimiento del listado;
- preservar los filtros de Cobranza, búsqueda y En abandono.


## Mapping aprobado — estados visibles punto 01

El filtro visible de **Pedidos confirmados** debe usar exactamente:

- Todos
- Confirmado
- Procesados
- En tránsito
- En destino
- No encontrado en Shalom
- Finalizado

Mapping funcional propuesto sobre los datos actuales:

- **Confirmado**: pedido confirmado sin avance logístico relevante; sin shipment y estado logístico `pending_voucher`.
- **Procesados**: pedido ya trabajado por Logística pero aún no está En tránsito/En destino/Finalizado. Incluye `voucher_validated`, `packing`, `ready_for_dispatch` y shipment `at_origin`.
- **En tránsito**: `order_shipments.logistic_status = in_transit`.
- **En destino**: `order_shipments.logistic_status = at_destination`.
- **No encontrado en Shalom**: shipment con error de pedido/guía no encontrada, principalmente `tracking_state = requires_attention` con `last_error_code = not_found` o equivalente de orden no disponible.
- **Finalizado**: `order_shipments.logistic_status = delivered` / tracking_state delivered.

Regla de precedencia:
1. Finalizado
2. No encontrado en Shalom
3. En destino
4. En tránsito
5. Procesados
6. Confirmado

Objetivo adicional acordado:
- usar la misma clasificación visible en la fila de Pedidos confirmados;
- posteriormente reutilizarla como etiqueta en cada chat de Logística asociado a un pedido confirmado;
- junto a esa etiqueta, mostrar también el estado de cobranza: Con saldo / Sin pagar / Pago parcial / Pagado.

No exponer estados técnicos como held/pending/sending/sent/acknowledged/failed/dead al usuario.


## Alcance UX definitivo — estados + cobranza en Pedidos e Inbox

### Pedidos confirmados

Mantener filtros separados y combinables:

1. **Estado Shalom / logístico**
   - Todos
   - Confirmado
   - Procesados
   - En tránsito
   - En destino
   - No encontrado en Shalom
   - Finalizado

2. **Cobranza**
   - Todos
   - Con saldo
   - Sin pagar
   - Pago parcial
   - Pagado

No reemplazar ni mezclar el filtro de Cobranza con el de estados.

### Inbox de Logística

Al costado de **Etiquetas** agregar dos filtros adicionales:

1. **Estado Shalom / logístico**
   - Todos
   - Confirmado
   - Procesados
   - En tránsito
   - En destino
   - No encontrado en Shalom
   - Finalizado

2. **Cobranza**
   - Todos
   - Con saldo
   - Sin pagar
   - Pago parcial
   - Pagado

Los filtros deben ser combinables con Etiquetas y con la búsqueda existente.

### Etiquetas visibles por chat

Para cada conversación del Inbox que tenga al menos un pedido confirmado asociado, mostrar debajo del chat chips visibles de:

- estado logístico / Shalom;
- estado de cobranza.

Ejemplos:
- `En destino` + `Pago parcial`
- `En tránsito` + `Pagado`
- `Procesados` + `Sin pagar`

Chats sin pedido confirmado no muestran estos chips.

Usar exactamente el mismo mapping de negocio en Pedidos confirmados e Inbox para evitar inconsistencias entre pantallas.


## Diseño técnico — filtros Estado + Cobranza en Inbox

### Hallazgo de arquitectura

`ConversationList` carga conversaciones con PostgREST y actualmente aplica en cliente:
- estado de conversación;
- unread/needs-human;
- etiquetas;
- compañía.

Con cuentas grandes (~30k conversaciones), los nuevos filtros de Estado logístico y Cobranza NO deben aplicarse solo sobre `conversations` ya cargadas, porque podrían ocultar coincidencias fuera del conjunto cargado.

### Diseño requerido

Crear un read-model/lookup server-side por conversación que derive:

- `business_logistics_status`:
  - confirmed
  - processed
  - in_transit
  - at_destination
  - shalom_not_found
  - finalized

- `financial_status`:
  - balance
  - unpaid
  - partially_paid
  - paid

Fuente:
- `order_confirmations`
- `order_logistics`
- `order_shipments`
- `order_financials`

La clasificación debe usar el pedido confirmado asociado a la conversación y el mismo mapping de negocio acordado para Pedidos confirmados.

### Inbox UI

Junto a `Etiquetas`, agregar:
- filtro Estado
- filtro Cobranza

Ambos combinables con:
- búsqueda;
- unread/abiertas/cerradas;
- Etiquetas;
- compañía.

### Chips por chat

En `ConversationItem`, debajo del último mensaje y antes/de forma compatible con las tags actuales, mostrar:
- chip del estado logístico;
- chip del estado de cobranza.

Solo si la conversación tiene pedido confirmado.

No reemplazar las tags del contacto.

### Rendimiento

- evitar query por fila;
- preferir lookup batch/read-model por las conversaciones devueltas;
- el filtro debe resolverse server-side para resultados completos;
- no romper búsqueda progresiva por teléfono;
- no empeorar unread/realtime;
- mantener account isolation/RLS.

### Pedidos confirmados

Agregar el mismo filtro Estado como bloque separado del filtro Cobranza.

No reemplazar Cobranza.

El mapping debe vivir en un único helper compartido para Inbox y Pedidos confirmados.


## Incidente QA en producción — 2026-11-28

Estado actual:
- producción recuperada y healthy;
- imagen productiva preservada: `wacrm-app:customer-templates-2242fc4d`;
- commit productivo preservado: `2242fc4d60a66bc7eba2fa95f6df9e24db7fbb39`;
- no hubo deploy ni migration del trabajo de filtros.

Causa probable del incidente:
- ejecución de suite completa de tests en la VPS productiva;
- creación de base temporal `scratch_filters` dentro del Postgres productivo;
- uso temporal de PostgREST/QA en el host productivo;
- carga extrema del servidor y posterior reinicio del host.

Regla permanente desde este incidente:

**PRODUCCIÓN NO ES ENTORNO DE DESARROLLO/QA.**

Queda prohibido en la VPS productiva:
- suites completas de tests;
- builds pesados de desarrollo/QA;
- bases de datos scratch/temporales;
- PostgREST temporales;
- contenedores QA;
- benchmarks;
- pruebas de carga;
- EXPLAIN/queries pesadas sobre datos productivos;
- cualquier proceso experimental que compita con la aplicación.

Permitido en producción:
- lectura liviana;
- prechecks;
- backup;
- candidato ya validado;
- deploy/cutover autorizado;
- healthchecks;
- smoke tests ligeros;
- observación post-deploy.

Todo desarrollo, suite completa, benchmark y validación pesada debe ejecutarse en CI o en un entorno aislado fuera de producción.

### Estado de la mejora de filtros

Claude reportó una rama LOCAL:
`feat/logistics-financial-inbox-filters-20261128`

Commit local reportado:
`0a943bb2`

Al verificar GitHub, ni la rama ni ese commit existen remotamente.

Por tanto:
- no considerar ese código respaldado en GitHub;
- no desplegarlo;
- antes de continuar, subirlo desde el entorno donde existe o reconstruirlo de forma segura desde producción en un entorno aislado;
- no volver a validarlo en la VPS productiva.


## Rama de filtros respaldada en GitHub

Rama:
`feat/logistics-financial-inbox-filters-20261128`

SHA remoto:
`3dc4b9c3bf718af318bb4aff06043bb41a7f50dc`

Base:
`2242fc4d60a66bc7eba2fa95f6df9e24db7fbb39`

Estado:
- 1 commit sobre producción;
- 17 archivos;
- autor/committer corregido a Alexis Casas con correo noreply;
- sin secretos ni datos personales detectados;
- documentación sanitizada para no publicar volúmenes operativos reales;
- no hubo deploy, tests, build, lint ni typecheck en producción.

Siguiente paso:
- validar la rama fuera de producción mediante GitHub Actions / CI;
- no ejecutar suites completas ni builds en la VPS productiva.
