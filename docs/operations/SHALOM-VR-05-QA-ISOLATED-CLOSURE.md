# SHALOM-VR-05 — Protocolo de cierre en QA aislado (NO producción)

**Estado:** **QA-01 ejecutado en GitHub Actions el 08–09/12/2026 (sección E)**; **no ejecutado en la VPS**. Fuente de cambios: PR #309 (rama `feat/shalom-voucher-replacement-isolated-20261208`). No sustituye la aprobación para integración ni producción.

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
1. Congelar el SHA y comparar código, migraciones `20270115000000..20270115000006` y checksums: `000000..000004` (VR-01 a VR-06) vienen del PR #309; `000005` (VR-07) y `000006` (VR-08) existen solo en la rama QA.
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
| VRQ-17 | Preparar manualmente el envío del voucher V2/V3 vigente con V1 ya notificado | El claim SQL selecciona exclusivamente el voucher vigente, crea un único registro nuevo; el doble clic se rechaza; V1 permanece `sent` y el estado no retrocede. El archivo enviado es el vigente. Meta siempre simulado: ningún envío real en QA. |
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

## E. QA-01 en GitHub Actions (resultado)

- Rama temporal `qa/shalom-vr-qa01-20261208`, sin PR. Base `df7feaca` (producción al 08/12) + merge de `74daaf16` (PR #309), **sin conflictos ni diferencias de integración**.
- Workflow `.github/workflows/shalom-vr-qa01.yml`, [ejecución 48193377480](https://github.com/AlexisCasas/wacrm/actions/runs/48193377480), SHA probado `1c49e28280cd416414bb57f137f4092b1eabdc4a`. Supabase desechable, datos sintéticos, sin secretos del repositorio.
- Red: cerrada tras instalar y compilar, y **comprobada antes de cualquier prueba** (Meta, internet y salida de contenedores rechazados por firewall; hosts Shalom inalcanzables; sin variables Shalom). WhatsApp simulado.

| Resultado | Detalle |
|---|---|
| VRQ-01 a VRQ-18 | **PASS** (79/79 comprobaciones, incluidas SQL, API, Storage, navegador y dos sesiones de base de datos) |
| Embalaje en navegador con VR encendido | PASS 3/3 |
| Regresión frente a `df7feaca` | 0 regresiones; build, typecheck y lint PASS en ambos |
| Fallan igual en producción | 11: 10 pruebas (`manual-receipt-resolution`, `customer-message` día 15) y `dispatch-ledger-test.sql` |
| No ejecutadas | 230 pruebas que la suite omite por requerir entorno propio (entre ellas motor de Flows por HTTP, estado de webhook, Sheets, audio) |

### Correcciones hechas en la rama QA (no están en el PR #309)

| ID | Defecto | Corrección |
|---|---|---|
| VR-07 | La auditoría de autorización de destino impedía borrar en cascada pedido/cuenta; la revisión admitía 200 caracteres y el pedido 150 | Migración `000005`; límite 150 en API y pantalla. La auditoría sigue sin admitir `UPDATE` ni borrado directo |
| VR-08 | V2/V3 perdía el DNI revisado en V1: el envío fallaba (`voucher_data_incomplete`) si el pedido no tenía DNI propio | Migración `000006` |
| VR-09 | Tras enviar V2 la tarjeta seguía diciendo «pendiente de envío» hasta reabrir el pedido | La tarjeta vuelve a leer cuando cambia el panel |

### Riesgos residuales

1. La revisión del candidato no pide DNI: V2 conserva el de V1. Si el voucher corregido es para otro destinatario, no hay dónde cambiarlo.
2. V2 queda sin pago asociado, así que Pagos puede volver a sugerirlo como comprobante aunque V1 ya esté registrado. Visto en el código; no probado.
3. Una cuenta con cualquier edición de pedido no se puede borrar (guard de `order_edits`, previo a VR; no se cambió).
4. Migraciones probadas desde una base vacía, no sobre una copia de los datos productivos.
5. Sin prueba contra Meta ni Shalom reales; navegador solo Chromium.
6. Si producción avanzó respecto de `df7feaca`, hay que rehacer la integración y repetir este workflow.

**Veredicto:** QA funcional aislado **PASS**. **NO autoriza** merge ni despliegue.

## F. QA-02: destinatario (VR-10) y aislamiento de Pagos (VR-11)

- Misma rama temporal, desde `b0f1b427`. SHA probado `b0d9a4d0e5516fb57b2151a4dd2f63793650da5f`, [ejecución 48199766735](https://github.com/AlexisCasas/wacrm/actions/runs/48199766735). Supabase desechable, datos sintéticos, red cerrada y comprobada, WhatsApp simulado, sin Shalom.
- La [primera ejecución](https://github.com/AlexisCasas/wacrm/actions/runs/48197551661) (`35726453`) falló: la activación no devolvía `recipient_changed` (código) y `qa02.sql` tenía un error de sintaxis (prueba). Ambos corregidos.

| Comprobación | Resultado |
|---|---|
| VR-10 SQL 1-6: formato, roles, motivo y confirmación, autorización caducada, evidencia histórica, candidato sin DNI | **PASS** |
| VR-10 API 1-4: validación, mismo DNI, DNI distinto, V3, avisos con el DNI nuevo, destino + destinatario | **PASS** |
| VR-11 SQL 1-3: pago, importe y saldo intactos; pago que cita V1 corregible; V1 sin citar rechazado | **PASS** |
| VR-11 API 1-2: voucher corregido nunca sugerido; voucher normal sí; comprobante V1 legible | **PASS** |
| Navegador: DNI, autorización, activación y Pagos sin sugerencia | **PASS** |
| VRQ-01 a VRQ-18 y embalaje con VR encendido | **PASS** |
| Regresión frente a `df7feaca` | 0 regresiones (Pagos 217/217); build, typecheck y lint PASS |
| Fallan igual en producción / omitidas | Las mismas 11 y la misma limitación de QA-01 |

### Comportamiento

- La revisión exige el DNI impreso en el voucher nuevo (8 a 12 dígitos); no se hereda ni se precarga desde V1.
- Si difiere del vigente: Supervisor, motivo (10-300) y confirmación del cliente, atados a las versiones revisadas. Al activar, V2 y el pedido llevan el DNI nuevo; V1, la autorización y `order_edits` conservan el anterior.
- Pagos no sugiere un voucher nacido de una corrección.
- Migraciones nuevas: `000007` y `000008`. Sin variables ni flags nuevos.

### Riesgos residuales (sustituyen los puntos 1 y 2 de la sección E)

1. `000008` toca una función de Pagos (`order_payments_check_evidence`): excepción limitada a un voucher reemplazado por VR **y** ya citado por un pago del mismo pedido. Requiere aceptación del responsable.
2. La API de Pagos sigue aceptando el id de V2 si se envía explícitamente (regla general sin cambios). Un V1 no citado antes de la corrección ya no se puede vincular.
3. La edición de pedido existente permite cambiar `order.dni` sin Supervisor. La regla VR compara contra el DNI del voucher vigente.
4. Si el DNI del pedido y el de V1 ya diferían y se mantiene el de V1, el pedido no se modifica: la diferencia previa persiste en los avisos que usan `order.dni`.
5. Corregir un error de tipeo del DNI también exige Supervisor. No se admiten pasaportes con letras.
6. `messages/ko.json` no tiene los textos de VR (ya ocurría en el PR #309).
7. `000000`-`000008` y la aplicación deben integrarse juntos (`000007` cambia la firma de la revisión).
8. Siguen vigentes los puntos 3 a 6 de la sección E.

**Veredicto:** **GO para preparar la integración**, sujeto al punto 1. **NO-GO para producción**: no autoriza merge ni despliegue.

## G. QA-03: evidencia financiera (VR-12/VR-13) y compatibilidad con producción

- Rama `qa/shalom-vr-qa01-qa03-20261208`. SHA probado `aa11864a8dba38e5372053889d3a50fdee241e17`, [ejecución 48211047197](https://github.com/AlexisCasas/wacrm/actions/runs/48211047197) (intento 3, todos los jobs en verde).
- Base de comparación: producción `67144829` (FLOW-01). Producción cambió dos veces durante QA: `df7feaca` → `0e66686c` → `67144829`. Ambos commits se incorporaron a la rama QA; ninguno trae migraciones ni toca archivos de VR salvo textos en `messages/`.
- Sustituye la sección F en lo relativo a Pagos: un voucher sustituido o nacido de una corrección ya **no** puede respaldar un pago nuevo, ni siquiera enviándolo a propósito.

| Caso | Comprobación | Resultado |
|---|---|---|
| F-01 | V1 reemplazado no justifica un pago nuevo (SQL, API, concurrencia, tras V3) | **PASS** 4/4 |
| F-02 | V2/V3 no justifican un pago nuevo | **PASS** 4/4 |
| F-03 | El pago histórico se corrige conservando V1: idempotencia, saldos, auditoría, solo Supervisor, navegador | **PASS** 9/9 |
| F-04 | Ningún otro pago reutiliza V1, incluido uno sin comprobante | **PASS** 5/5 |
| F-05 | El voucher normal sigue sirviendo; las correcciones sin reemplazo funcionan como antes | **PASS** 4/4 |
| F-06 | Aislamiento por cuenta y pedido; propietario, `SECURITY DEFINER`, `search_path` y permisos sin cambios | **PASS** 4/4 |
| F-07 | VRQ-01 a VRQ-18, QA-02 y regresiones | **PASS** |

| Regresión frente a `67144829` | Resultado |
|---|---|
| Integración (código y esquema nuevos) | 0 regresiones; Pagos 217/217; build, typecheck y lint PASS |
| Código de producción sobre el esquema nuevo | 0 regresiones (ventana de despliegue y reversión de imagen) |
| Aplicación de `000000`-`000010` sobre los propietarios de producción | PASS: una transacción como `supabase_admin`; como `postgres` falla |
| Fallan igual en producción | 11 (las de QA-01) |
| Omitidas por la suite | 263 |

### Defectos encontrados y corregidos

| Ejecución | Defecto | Corrección |
|---|---|---|
| [48202410358](https://github.com/AlexisCasas/wacrm/actions/runs/48202410358) (`4339618f`) FAIL | `000009` rompía **toda** corrección de pagos, con o sin reemplazo: el alias `a` chocaba con la variable `a` (4 regresiones) | `000010` |
| [48204547001](https://github.com/AlexisCasas/wacrm/actions/runs/48204547001) (`8f016f06`) FAIL | Al corregir un pago sin comprobante, la comparación con `NULL` saltaba la validación y se podía adoptar un voucher sustituido del pedido | `000010` (`COALESCE(..., FALSE)`) |
| Misma ejecución | Prueba VRQ-10: inyectaba su disparador como `postgres` en una tabla de `supabase_admin` | Solo la prueba |

`000009` **nunca** debe aplicarse sin `000010` en la misma transacción.

### Observaciones de la infraestructura de QA

- En el intento 2 la comprobación de aislamiento falló (un proceso bloqueado alcanzó `api.github.com`). No se ejecutó ninguna prueba; causa no determinada; el intento 3 bloqueó todos los destinos.
- En el intento 1, `calling-panel.test.tsx` falló una vez en la pasada «código de producción»; es una prueba de interfaz sin base de datos y pasó al repetir.

### Riesgos residuales

1. Si el pago que citaba V1 se anula o rechaza, V1 no se puede volver a usar: hay que subir un comprobante de pago. Un V1 no citado antes del reemplazo tampoco.
2. Un pago registrado sobre V1 antes del reemplazo y aún sin confirmar se puede confirmar.
3. La edición de pedido existente permite cambiar el DNI sin Supervisor. Si el DNI del pedido ya difería del de V1 y se mantiene el de V1, el pedido no cambia.
4. DNI/carné de 8 a 12 dígitos; sin pasaportes con letras. Corregir un error de tipeo exige Supervisor.
5. `messages/ko.json` no tiene los textos de VR.
6. Los PR de Fase 3 (#279, #307) redefinen `review_order_document`; no se probaron junto con VR.
7. Sin prueba sobre una copia de datos reales ni contra Meta o Shalom reales; navegador solo Chromium.
8. Una cuenta con ediciones de pedido no se puede borrar (previo a VR).

**Veredicto:** QA-03 **PASS**. **GO para preparar la integración**; **NO-GO para producción**. Plan vigente en `SHALOM-VR-07-CUTOVER-AND-RECOVERY.md`.
