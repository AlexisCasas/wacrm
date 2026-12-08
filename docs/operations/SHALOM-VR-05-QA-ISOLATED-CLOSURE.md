# SHALOM-VR-05 — Protocolo de cierre en QA aislado (NO producción)

**Estado:** procedimiento preparado, **no ejecutado en la VPS**. Fuente de cambios: PR #309 (rama `feat/shalom-voucher-replacement-isolated-20261208`). No sustituye la aprobación para integración ni producción.

## Hallazgo y regla de entrada

La auditoría `docs/orders/voucher-drafts/QA-FINAL-PLAN.md`, realizada el **02/12/2026**, indicó que **no existía una pila QA reutilizable** en la VPS compartida y que la carga excedía el umbral del proyecto. Es evidencia histórica, **no una medición de hoy**. Se debe repetir una auditoría **solo lectura** antes de intentar pruebas en esa VPS. Nunca asumir que una base llamada `qa` está aislada ni reutilizar volúmenes residuales.

**NO-GO inmediato** si hay recursos insuficientes, clientes reales, conexión a base o bucket de producción, contenedores QA mezclados en redes/volúmenes productivos, WABA o webhook productivos, o necesidad de modificar proxy/dominios compartidos. En tal caso, realizar el QA funcional en un host temporal **separado** o una pila desechable equivalente. No levantar ni construir contenedores pesados sobre la VPS cargada.

## A. Preflight de solo lectura (sin modificar servicios)

Registrar hora UTC y SHA de la rama (el SHA de los tests debe ser **el mismo** que el de la imagen/código QA). Evidenciar quién ejecutó y en qué host sin publicar accesos privados. Con permiso de lectura del host seleccionado:

```sh
date -u
hostname
uptime
free -h
df -h
docker ps --format '{{.Names}} {{.Status}} {{.Image}}'
docker network ls --format '{{.Name}}'
docker volume ls --format '{{.Name}}'
```

Estos comandos **no acreditan aislamiento por sí solos**. Confirmar por separado (sin imprimir contraseñas, tokens ni archivos `.env`):
- Base Postgres **independiente** de `supabase-db` y de las bases de otros proyectos; comprobación con datos sintéticos exclusivamente.
- Contenedores, volúmenes, buckets, roles y redes QA identificados como QA, sin conexiones productivas.
- Aplicación QA sin alias `wacrm-app` ni sustitución del servicio `wacrm-app-1`; sin cambios al Caddy compartido.
- Capacidad disponible y autorización explícita para reservarla; no ejecutar pruebas en horas pico ni con carga elevada.
- Meta/Shalom: **sin credenciales ni webhooks productivos**. No se realizan envíos ni consultas a clientes reales.

Si cualquier comprobación no puede demostrarse, registrar `QA_VPS_NO_GO` y detenerse antes de crear, conectar o cambiar nada. El resultado verde de GitHub Actions usa entornos desechables y **no** prueba automáticamente la VPS existente.

## B. Preparación limitada a una pila QA realmente aislada

Solo después del preflight y de la autorización específica para trabajar en ese QA:
1. Congelar el SHA y comparar código, migraciones `20270115000000..03` y checksums con el PR #309.
2. Base vacía o sintética, cuenta QA, usuarios con roles Supervisor/Logística/Comercial, pedidos y dos vouchers **sintéticos**; nunca duplicar chats, DNI ni pagos reales.
3. Habilitar los interruptores de reemplazo, activación y cambio de destino **únicamente en esa aplicación/base QA**; guardar evidencia de que en producción siguen apagados. Los valores de entorno son `WACRM_SHALOM_VOUCHER_REPLACEMENT_PREVIEW`, `WACRM_SHALOM_VOUCHER_REPLACEMENT_WRITE_ENABLED`, `WACRM_SHALOM_VOUCHER_REPLACEMENT_ACTIVATE_ENABLED` y `WACRM_SHALOM_VOUCHER_DESTINATION_CHANGE_ENABLED`, más los flags de cuenta. Nunca copiar secretos productivos.
4. Verificar que el entorno QA no tiene egress de envío a Meta ni cron real de Shalom. Se prueban transiciones internas y datos ficticios.

## C. Matriz funcional y de seguridad

| ID | Escenario | Resultado obligatorio |
|---|---|---|
| VRQ-01 | Flags apagados | No aparece botón ni API operativa; pedido original intacto. |
| VRQ-02 | Logística, mismo destino, pedido sin salida | Solo si elegible: V1→V2; estado no retrocede; V1 conservado y V2 único validado. |
| VRQ-03 | Pedido Procesado / `voucher_direct` | Solo Supervisor; persiste `ready_for_dispatch` y `ready_via_voucher_dispatch_id` original. |
| VRQ-04 | Revisión con nuevo destino SIN autorización | Activación rechazada; estado, destino, guía y voucher sin cambios. |
| VRQ-05 | Autorización Supervisor con motivo insuficiente o sin declaración del cliente | API rechaza; cero escrituras de cambio. |
| VRQ-06 | Autorización por Logística, Comercial u otra cuenta | Rechazada, sin filas de autorización. |
| VRQ-07 | Autorizar destino correcto | Registro append-only; **no** activa voucher ni modifica pedido. |
| VRQ-08 | Cambiar candidato/revisión, versión logística o guía después de autorizar | Autorización anterior no sirve; no se activa V2. |
| VRQ-09 | Activación con autorización vigente | Solo `destination` auditado vía `order_edits`, V2 vigente, guía versionada. Pagos/importes intactos. |
| VRQ-10 | Fallo simulado durante activación | Rollback de destino, documento, guía y auditoría del cambio. |
| VRQ-11 | Dos operadores activan a la vez / reenvío idéntico | Una sola activación; replay sin efecto secundario. |
| VRQ-12 | En tránsito, destino, entregado, cerrado, cancelado, mensaje `sending/uncertain` | Siempre bloqueado; no se resetea tracking. |
| VRQ-13 | Guía duplicada / archivo V2 ausente o alterado / cuenta equivocada | Rechazo seguro sin cambiar V1. |
| VRQ-14 | Aviso histórico `sent` de V1 y nueva comunicación de V2 pendiente | El aviso V1 se conserva como prueba; no se falsifica `sent` para V2 ni se manda plantilla automáticamente. |
| VRQ-17 | Preparar manualmente el envío del voucher V2/V3 vigente con V1 ya notificado | El claim SQL selecciona exclusivamente el voucher vigente, crea un único registro nuevo `claimed`; el doble clic se rechaza; V1 permanece `sent` y el estado Procesado no retrocede. No enviar a Meta durante QA sintético. |
| VRQ-18 | Un claim tardío intenta usar V2 cuando V3 ya es vigente | El trigger de cuenta opt-in toma el bloqueo logístico y rechaza la fila `claimed`/`sending` del voucher obsoleto; no hay comunicación Meta, no cambia el pedido, ni se altera la evidencia histórica. |
| VRQ-15 | Pantalla y API con permisos deshabilitados o denegados | Ocultan acciones y rechazan operaciones de un usuario no autorizado. |
| VRQ-16 | Cambio que exige también agencia, departamento o tarifa | **NO-GO funcional**: no efectuar cambios implícitos; obtener definición y autorización específicas. |

Para cada caso guardar resultado PASS/FAIL, SHA, captura anonimizada, registro SQL/API sin datos reales y estado antes/después. Un `PASS` solo en CI no reemplaza la evidencia del entorno objetivo.

## D. Evidencia mínima y decisión

- HEAD exacto del PR y la versión de la imagen de QA, sin diferencia funcional.
- Resultado de aislamiento y capacidad, incluyendo entornos/redes/volúmenes; sin secretos.
- Matriz VRQ-01..18 firmada por ejecutor; evidencia de `ROLLBACK` y de que no salió mensaje Meta.
- Comparación de estados antes/después: pedido, voucher, guía, pagos, audit trail y plantilla enviada originalmente.
- Confirmación de que no se tocaron Comercial, Flows, Caddy, producción ni cuentas reales.

**GO para cerrar QA funcional** solo con aislamiento comprobado, matriz aprobada y sin bloqueos abiertos. **GO productivo** requiere decisión explícita adicional, reconciliación con la base de producción, revisión de riesgos operativos, procedimiento de reversión y ventana controlada. Este protocolo no autoriza merge ni despliegue.
