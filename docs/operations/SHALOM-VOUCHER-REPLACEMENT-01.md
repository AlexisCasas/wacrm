# SHALOM-VR-01 — Reemplazo supervisado de vouchers Shalom

**Estado: INCREMENTO 2 (carga de candidato en QA) / NO-GO para despliegue.** Solo rama aislada desde `bd9a6069`. Sin merge, despliegue, migración, cambio de variable ni contacto con Shalom, Supabase productivo o Meta.

## Caso de negocio (audio 08/12/2026)
Después de confirmar/procesar un pedido, Shalom a veces presenta «envío no encontrado», se corrige un destino equivocado o el cliente pide cambiar agencia. El operador registra un nuevo voucher y necesita adjuntarlo al pedido sin perder el anterior. Se mostrará el **último voucher VALIDADO Y VIGENTE** (no el más recientemente subido). El historial de V1, V2, etc. permanece.

## Entregado en el incremento 1
- Política pura `assessVoucherReplacement` para estados, cierre, transportista, guía y envíos de mensajes inciertos.
- Pruebas unitarias sintéticas que cubren bloqueos y motivos.
- `GET /api/orders/logistics/orders/[orderId]/voucher-replacement`: solo consulta y **404 por defecto**, activable únicamente para previsualizar en entorno separado mediante `WACRM_SHALOM_VOUCHER_REPLACEMENT_PREVIEW=true`; siempre responde `preview_only: true, write_enabled: false`. No hay POST ni cambio de datos. Un resultado «eligible» **no es autorización para modificar**.
- Consulta con sesión y permisos Logística/Supervisor existentes, y filtros `account_id` en todas las tablas. No devuelve documentos, guías, números personales ni datos de otros pedidos.

## Bloqueadores descubiertos en producción (no eludir)
1. `register_order_document`, `save_order_voucher_draft`, `review_order_document` y la UI se cierran durante `packing` o `ready_for_dispatch`.
2. `order_logistics_guard` congela `ready_for_dispatch` y el voucher durante `packing`; para `voucher_direct`, `ready_via_voucher_dispatch_id` está ligado al documento y envío de plantilla originales.
3. `order_documents_one_validated_voucher` impide dos vouchers activos; `order_logistics.voucher_document_id` debe apuntar al validado. Cambiar únicamente un índice o un botón rompe la integridad.
4. `order_voucher_notice_sent` calcula Procesado desde el voucher vigente y un despacho enviado **de ese mismo voucher**. No se puede sustituir la referencia y conservar automáticamente Procesado sin diseñar la semántica de «voucher corregido con aviso previo» y sin permitir confirmaciones falsas.
5. H1 sincroniza automáticamente solo guías de origen `voucher_auto`; una guía manual discrepante se suspende. Toda sustitución de `identifier_version` invalida consultas viejas y modifica futuras alertas/avisos.
6. `order_shipment_voucher_messages` está versionado por guía, con resultados `uncertain` que requieren resolución humana, no reenvío.

## Diseño del siguiente incremento (NO IMPLEMENTADO)
- Una **operación transaccional separada** en base de datos (no cambiar globalmente los bloqueos). Auditoría append-only, motivo requerido, autorización, `expected_version`, idempotencia `request_key`, validación de cuenta y bloqueo por pedido/guía.
- Carga en bucket privado como **candidato**, validación humana de número/código y destino; antes de la aprobación V1 sigue vigente. Tras aprobar V2, la RPC conserva V1 como `superseded` y cambia el puntero vigente atómicamente. Evitar que una carga fallida modifique V1.
- No retroceder estados, no repetir embalaje, no tocar pagos. Para estado `ready_for_dispatch`, especialmente `voucher_direct`, preservar la prueba del aviso enviado originalmente y mostrar «corrección pendiente de comunicar» en vez de falsificar `sent` del nuevo voucher. Esto necesita modelo explícito y QA de la vista derivada.
- Guía misma = no reiniciar tracking; guía diferente = validar que no esté usada en otro pedido, y actualizar únicamente a través de la corrección versionada. No reiniciar guías manuales de forma automática sin resolución humana. No sincronizar si pedido en tránsito, destino, entregado, anulado o finalizado.
- Política inicial: Logística para `voucher_validated`/`packing` si no ha salido; Supervisor para `ready_for_dispatch`; estados avanzados bloqueados. Todo se revalidará en RPC, no confiar en el GET.
- Ninguna plantilla WhatsApp automática por el cambio, y verificar que los intentos de envío anteriores no estén `sending`/`uncertain`.

## Puertas obligatorias para GO
1. Comprobar la línea productiva real y el ledger de migraciones antes de integrar; no inferir estado de VPS de la rama Git.
2. SQL en base desechable, rollback, concurrencia doble operador, RLS multicuenta, idempotencia y prueba de caída a mitad de carga.
3. Regresión de Procesado, Shalom H1/H2, pack-skip, otras agencias, plantilla de voucher, estados y alertas Fase 3.
4. CI Lint/Typecheck/Test/Build + revisión del diff y del QA aislado.
5. **Autorización separada y explícita del operador** para cualquier migración, cambio de entorno, merge, envío o despliegue.

**Ni un preflight PASS ni CI verde equivale a GO productivo.**

## Incremento 2 — implementado en PR #309 (sin GO)

- Migración aditiva `20270115000000_shalom_voucher_replacement_staging.sql`: tabla independiente `order_voucher_replacement_candidates`, RLS por cuenta, un candidato pendiente por pedido, RPC transaccional `stage_shalom_voucher_replacement`, switch `order_logistics_settings.shalom_voucher_replacement_enabled` **FALSE** por defecto. Solo `service_role` ejecuta la RPC; la sesión y su rol se validan en servidor y DB.
- `POST /api/orders/logistics/orders/[orderId]/voucher-replacement`: carga un PDF/imagen al bucket privado, comprueba el tipo REAL del archivo, hash, límite 8 MB, motivo obligatorio, clave idempotente, cuenta/estado/rol/tracking, y deshace la carga privada ante rechazo de la RPC.
- `GET` preflight y `GET .../[candidateId]/url` de solo lectura y URL firmada con expiración. Nunca retornan rutas privadas ni contenido del voucher sin validación de cuenta.
- UI de QA en el detalle de Pedidos Confirmados, solo montada cuando `WACRM_SHALOM_VOUCHER_REPLACEMENT_PREVIEW=true`; la API de carga requiere ADEMÁS `WACRM_SHALOM_VOUCHER_REPLACEMENT_WRITE_ENABLED=true` y el flag de la cuenta. No se cambiaron variables de ningún entorno.
- Contratos: el voucher V1 sigue validado y activo; el candidato V2 **no entra en `order_documents`**, no cambia `order_logistics`, `order_shipments`, pagos, mensajes, etiquetas ni el estado Procesado; **no hay aprobación ni activación de V2**. El archivo no puede usarse en plantillas antes de aprobarse.

### Controles adicionales pendientes
- CI de nueva migración, prueba SQL con ROLLBACK, prueba HTTP de subida idempotente y comprobación visual.
- Aprobación de reemplazo transaccional, tratamiento formal de la condición Procesado y vínculo de envío `ready_via_voucher_dispatch_id`, recomprobación de la guía y pruebas de concurrencia. No liberar aún al equipo operativo.

### Seguridad
El switch por cuenta y las dos variables de entorno no se deben activar en producción durante estos incrementos. Nada de despliegue, migraciones productivas ni cambios en procesos de WhatsApp.

## Incremento 3 — revisión y retiro, SIN ACTIVAR V2

Migración propuesta: `20270115000001_shalom_voucher_replacement_review.sql`. Añade número y código de guía revisados manualmente, destino revisado, versión optimista y auditoría append-only. RPCs sólo para `service_role`: `review_shalom_voucher_replacement` (valida formato, guía duplicada, roles, pedido vigente y estados), y `withdraw_shalom_voucher_replacement` (retira lógicamente un candidato equivocado, conservando el archivo). Ambas conservan V1, Procesado, Shalom, pagos y mensajes sin cambios. **La corrección efectiva de la guía y activación de V2 permanece NO IMPLEMENTADA** hasta resolver el vínculo histórico con plantillas y la prueba integral.

En QA se debe comprobar revisión idempotente, conflicto de guía, operador de otra cuenta, stale version, retiro y posibilidad de volver a cargar sin perder historial. Ninguna de las dos RPC tiene permiso de ejecución en navegador.

## Incremento 4 — activación transaccional (SOLO QA, NO-GO)

Migración: `20270115000002_shalom_voucher_replacement_activation.sql`. Introduce una fila append-only para cada activación V1→V2, validación repetida de permisos, versión de candidato/pedido/guía, revisión humana, bloqueo de seguimiento avanzado y comunicaciones inciertas. **Antes de autorizar**, verifica que el destino revisado sea igual al confirmado. Cambios de destino requieren otra funcionalidad aprobada.

La transacción marca V1 como superseded, registra V2 como único voucher validated, cambia el documento vigente sin alterar el estado de logística, versiona la guía Shalom usando la corrección existente y conserva el vínculo con el mensaje enviado para Processado. Para voucher_direct, `ready_via_voucher_dispatch_id` sigue apuntando al aviso original: la excepción en el trigger solo admite una activación auditable específica. Nunca se envía una plantilla automáticamente. El nuevo voucher V2 queda pendiente de comunicación al cliente; el aviso V1 continúa como prueba histórica, NO se copia ni falsifica en V2.

**Conmutadores OFF:** el flag por cuenta `shalom_voucher_replacement_enabled=false` de VR-02 y el futuro flag HTTP `WACRM_SHALOM_VOUCHER_REPLACEMENT_ACTIVATE_ENABLED=false`. No habilitar ninguno en producción hasta QA integral, revisión de snapshots de V1, pruebas de carrera y GO. El último commit de VR-03 estaba verde, pero VR-04 necesita validación propia.

**Alcance intencional:** los destinos distintos quedan bloqueados en VR-04 para no tocar `order_confirmations.destination` ni Comercial; diseñar el cambio autorizado de agencia/destino en incremento separado. No habilita cambios de envíos en tránsito, destino, entregados, anulados, finalizados o guías suspendidas.

## VR-05 — cambio de destino bajo autorización independiente (QA / NO-GO)

Migración `20270115000003_shalom_voucher_destination_approval.sql`. Agrega flag por cuenta `shalom_voucher_destination_change_enabled=false` (OFF), una tabla append-only de autorizaciones vinculadas a candidato+versión, destino original y destino nuevo, rol Supervisor, motivo obligatorio y declaración de confirmación con el cliente. RPC restringida a `service_role` registra autorización sin modificar el pedido. El envío sigue protegido ante movimientos de tránsito, destino, entrega, cierres y mensajes inciertos.

La activación de V2 permanece apagada por variables de servidor y flag de cuenta. Si el nuevo destino difiere del pedido, únicamente acepta una autorización vigente (misma versión de candidato, logística y guía), bajo Supervisor. Reutiliza `edit_order_confirmation` para actualizar SOLO `destination` y su auditoría `order_edits` **en la misma transacción** que V1→V2 y el ajuste de guía; cualquier error revierte todos los cambios. No cambia agencia, departamento, importes, pagos, Comercial, flujos ni mensajes WhatsApp. Una autorización no implica activación.

**Pendiente antes de GO:** ejecutar pruebas SQL con rollback para destino distinto, rechazo sin autorización, no supervisor, cambio de destino posterior a la autorización, envío en tránsito, concurrencia y fallo transaccional; validar UI/QA aislado. No habilitar flags ni desplegar.
