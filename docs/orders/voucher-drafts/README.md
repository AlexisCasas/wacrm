# VOUCHER-DRAFTS-01 — Borradores de voucher

**Estado:** desarrollo + pruebas automáticas. **NO desplegado, NO migrado en producción, NO fusionado.**
**Base:** `integ/orders-ui-release-20261201` @ `1719cfd0` (la imagen `wacrm-app:orders-ui-1719cfd0` que corre hoy en producción).
**Rama:** `feat/voucher-drafts-20261202`.

## 0. Decisiones del responsable (2 dic 2026) y mockup

- El ítem del mockup **«Marcar como validado»** ejecuta *borrador → en revisión* (RPC `submit_order_voucher_draft`); la validación real sigue siendo el paso existente de revisión, sin saltarse el flujo logístico. «Editar detalle» abre el diálogo de revisión/vista; «Eliminar voucher» abre la confirmación del mockup («¿Estás seguro de eliminar este voucher? Esta acción no se puede deshacer.», Cancelar / Eliminar). Nota informativa bajo el borrador y etiqueta ámbar «Borrador» con lápiz.
- QA: **solo CI de GitHub** (no se crea nada en el VPS). **Pendiente:** la comparación de capturas con el mockup requiere un job de CI con navegador (no existe todavía); no se afirma fidelidad visual sin esa evidencia.
- Ya no aplica el texto de confirmación de la primera especificación; rige el del mockup.

## 1. Auditoría inicial

### 1.1 Arquitectura actual del voucher (leída del código real)

| Capa | Objeto |
|---|---|
| Tabla | `public.order_documents` (kind `voucher`/`evidence`, `status`, `association`, `row_version`, `request_key` único por cuenta, `storage_path`, `content_hash`, `uploaded_by`) |
| Almacenamiento | bucket privado `order-docs`, ruta `account-<cuenta>/orders/<pedido>/vouchers/<doc>/<archivo>`; sin URL pública, URL firmada de 120 s (`documentSignedUrl`) |
| RPC (solo `service_role`) | `register_order_document`, `review_order_document` (`correct`/`validate`/`reject`), `begin/complete/fail_document_ocr`, `associate_order_document`, `start_order_packaging` |
| Auditoría | `order_logistics_events` (append-only; actor, hora, pedido, documento, tipo) escrita por `order_logistics_log` |
| Guard | trigger `order_documents_guard`: identidad inmutable, `validated/rejected/superseded/active` congelados |
| API | `POST/GET /api/orders/logistics/documents`, `GET …/[id]`, `…/[id]/url`, `…/[id]/review`, `…/[id]/ocr`, `…/[id]/process` |
| Servicios | `src/lib/orders/logistics/{documents,review,bulk,panel}.ts` |
| UI | `voucher-section.tsx` (lista + subir), `voucher-review-dialog.tsx` (revisión), `voucher-indicator.tsx`, `bulk-vouchers.tsx` |

### 1.2 Flujo real hoy

1. Subir desde el pedido ⇒ el archivo va al bucket y la fila nace **`pending_review`** (sin estado previo). Se abre el diálogo de revisión.
2. En revisión: OCR opcional (sugerencia), corrección manual, **Validar** (congela datos, versiona, supersede el anterior y pasa el pedido a `voucher_validated`) o **Rechazar**.
3. `start_order_packaging` (`voucher_validated → packing`) cierra el voucher: `register_order_document` y `review_order_document` devuelven `order_locked`; la UI muestra “El embalaje ya empezó: no se pueden subir ni validar más vouchers”.

### 1.3 Roles y permisos reales (no se inventó ninguno)

La autoridad es **una sola**, idéntica para ver / subir / revisar / validar: `order_integration_settings.logistics_mvp_enabled = TRUE` **y** `operational_role ∈ {logistics, supervisor}` **y** `account_role ∈ {owner, admin, agent}` (verificado en `resolveLogisticsAccess`, en RLS `order_logistics_access` y otra vez dentro de cada RPC con `order_logistics_actor`). `commercial`, sin área y `viewer` no ven ni operan.

**Matriz propuesta (sin ampliar ningún permiso):**

| Acción | logistics | supervisor | commercial | viewer / sin área | otra cuenta |
|---|---|---|---|---|---|
| Ver borradores | ✔ | ✔ | ✘ | ✘ | ✘ (404) |
| Crear borrador | ✔ | ✔ | ✘ | ✘ | ✘ |
| Eliminar borrador | ✔ | ✔ | ✘ | ✘ | ✘ |
| Enviar a revisión | ✔ | ✔ | ✘ | ✘ | ✘ |
| Revisar / validar | ✔ | ✔ | ✘ | ✘ | ✘ |

⚠ **Decisión pendiente para el responsable:** hoy no existe distinción entre “quien sube” y “quien valida”; cualquier usuario autorizado puede crear, enviar, eliminar y validar un borrador de cualquier compañero. Si se quiere “solo el creador (o supervisor) puede eliminar”, es una regla **nueva** que no implementé sin aprobación.

### 1.4 Incompatibilidades / hallazgos con el diseño pedido

1. **`pending_review` ya es “enviado a revisión”.** No existía estado previo; por eso `Borrador` es un estado **nuevo** (`draft`) antes de `pending_review`. “Enviar a revisión” = `draft → pending_review` y desde ahí **se reutiliza el RPC de revisión sin tocarlo**.
2. **Color:** el estado “En revisión” hoy es ámbar en esta sección; el borrador debe ser ámbar. Cambié “En revisión” a **azul** solo en `voucher-section` (el indicador de la lista de pedidos sigue ámbar). Revisar con diseño.
3. **Eliminación lógica:** el guard congela `rejected`; añadí el estado terminal `discarded`.
4. **Archivo físico (decisión del responsable, 2026-12-02):** al eliminar un borrador el archivo físico **se conserva** en el bucket privado `order-docs`; solo se marca la fila como `discarded`. Es una medida **provisional**, no una política de retención indefinida. Riesgo: un voucher subido por error puede contener datos de otro cliente y seguiría almacenado. Pendiente: definir un plazo de retención y un procedimiento de eliminación segura (con aprobación y trazabilidad).
5. **Embalaje (RF-06):** se conservó el bloqueo y **se aplicó también** a crear, enviar y eliminar borradores (sin excepciones). Consecuencia: un borrador creado antes del embalaje queda congelado e inmutable en un pedido ya en embalaje. Si se prefiere permitir eliminarlo, es una excepción que requiere aprobación.
6. **Pedido anulado:** se rechaza crear y enviar (`order_cancelled`); eliminar un borrador de un pedido anulado sí se permite.
7. **Pila Fase 3 concurrente:** las PR #208/#211 (pila #212) modifican `review_order_document` / `associate_order_document`. Esta migración **no redefine** ninguna función existente (solo agrega 4), pero **sí redefine `order_documents_guard()`** y reemplaza 3 CHECK. Si la pila F3 integra otro cambio al guard o a esos CHECK habrá que rebasar esta migración (marcado como riesgo).

## 2. Diseño técnico

### 2.1 Base de datos — `20261219000000_order_voucher_drafts.sql` (aditiva, reversible)
- `status` += `draft`, `discarded`; `voucher_shape` ampliado; `draft_shape` (borrador ⇒ voucher, con pedido, asociación `direct`).
- `order_logistics_events.event_type` += `voucher_draft_saved`, `voucher_draft_submitted`, `voucher_draft_discarded`.
- `order_documents_guard()`: un borrador solo puede pasar a `pending_review` o `discarded` y no cambia ninguna otra columna; `discarded` es terminal; `pending_review` nunca vuelve a `draft`.
- RPC nuevos (solo `service_role`, mismo `order_logistics_actor`): `save_order_voucher_draft`, `submit_order_voucher_draft`, `discard_order_voucher_draft` (sobre un helper interno `order_voucher_draft_transition`).
- Atomicidad / concurrencia: mismo orden de bloqueos que `review_order_document` (advisory lock del pedido → `FOR UPDATE` del documento) y re-verificación de estado dentro de la transacción. “Eliminar mientras otro lo envía”: la segunda operación ve el estado nuevo y recibe `not_draft` (409); **solo una es válida**. Reenvío = idempotente (`changed=false`, sin evento duplicado).
- No se modifican filas históricas (test estático + SQL).
- Los RPC existentes **no se tocaron**: ya rechazan (`frozen`) todo estado distinto de `pending_review`, por lo que un borrador no se puede validar, rechazar, corregir, leer por OCR ni asociar, y nunca toca `order_logistics`, pagos ni plantillas.

### 2.2 Backend
- `POST /api/orders/logistics/documents` acepta `as_draft=true` (exige `order_id`, sin lote).
- Nuevo `POST /api/orders/logistics/documents/[id]/draft` `{action: submit|discard, expected_row_version}` → `src/lib/orders/logistics/drafts.ts`.
- Listados / detalle / URL firmada excluyen `discarded`. Cuenta, usuario y rol salen de la sesión, nunca del request. Permisos: `authorize()` + RPC.

### 2.3 Almacenamiento
- El borrador usa el mismo bucket privado y la misma ruta; sin URL pública.
- Eliminar: solo la transición en BD (fuente de verdad); **no se toca Storage** (el archivo se conserva de forma provisional, ver §1). Una repetición tampoco lo toca. Los vouchers validados/rechazados/superados no se tocan jamás. Solo se eliminan objetos huérfanos de una subida fallida (nunca de una fila `discarded`).
- Al guardar: archivo primero, fila después; fila rechazada ⇒ el objeto huérfano se retira (comportamiento existente).

### 2.4 Frontend
- `Subir voucher` sin cambios. Nuevo botón **Guardar borrador** → diálogo con nombre y vista previa (imágenes; PDF sin vista) → **Cancelar / Guardar borrador**. La clave de idempotencia vive mientras dura el diálogo (reintento tras un fallo de red no duplica).
- Etiqueta **Borrador** ámbar punteada; “En revisión” azul; “Validado” verde.
- Menú `···` solo para borradores (Enviar a revisión / Eliminar borrador) cuando el embalaje no ha iniciado; confirmación **“¿Eliminar borrador?”** con el texto pedido y Cancelar / Eliminar borrador. Ver abre la vista previa existente.
- Doble clic: botones deshabilitados mientras hay una operación en curso; `expected_row_version` evita actuar sobre un estado ya cambiado.

### 2.5 Trazabilidad (RF-07)
Se reutiliza `order_logistics_events` (append-only): creó (`voucher_draft_saved`, actor + hora + pedido + documento), envió (`…_submitted`), eliminó (`…_discarded`). Sin ruta de archivo, sin URL, sin contenido del voucher en el `detail`.

## 3. Archivos modificados
`supabase/migrations/20261219000000_order_voucher_drafts.sql` (nuevo) · `supabase/ci/order-voucher-drafts-test.sql` (nuevo) · `.github/workflows/migrations.yml` (+1 paso) · `docs/orders/voucher-drafts/{README.md,ROLLBACK.sql}` · `src/lib/orders/logistics/{drafts.ts,documents.ts,panel.ts,review.ts}` · `src/app/api/orders/logistics/documents/route.ts` · `…/documents/[id]/draft/route.ts` (nuevo) · `src/components/orders/logistics/{voucher-section,voucher-review-dialog}.tsx`, `api.ts` · `messages/{es,en}.json` · pruebas: `drafts.test.ts`, `migration-voucher-drafts.test.ts`, `documents.test.ts`, `review.test.ts`, `logistics-ui.test.tsx`.

## 4. Casos de prueba obligatorios vs. cobertura

| Caso | Dónde se prueba |
|---|---|
| Guardar borrador / queda en Borrador | SQL `dr-1`; UI “saving posts the file as a draft” |
| Recargar: el borrador permanece | Es una fila persistida; listado con filtro `draft` (documents.test) · **pendiente en QA con navegador** |
| Ver borrador autorizado | UI + `documentSignedUrl` (RLS del llamante) · **QA navegador pendiente** |
| Eliminar borrador autorizado / cancelar | SQL `dr-2`; UI “deleting asks first” |
| Eliminar en revisión / validado | SQL `k-rev`, `dr-1` validado → `not_draft`; drafts.test |
| Sin permisos / otra cuenta | SQL (`comm`, `logiv`, `none`, `foreign`) |
| Enviar usa flujo existente | SQL: tras enviar, `correct` + `validate` existentes avanzan el pedido |
| Enviar dos veces | SQL (`changed=false`, un solo evento) |
| Eliminar mientras otro envía | Diseño por bloqueo (orden/fila) · **carrera en dos sesiones PENDIENTE** (no se escribió sin poder ejecutarla) |
| Embalaje | SQL `o2` (crear / enviar / eliminar → `order_locked`); UI sin menú ni botón |
| Fallo de red | UI: el diálogo permanece y el reintento reutiliza la clave |
| Voucher histórico / flujo logístico / integraciones | Los RPC existentes no cambian; las pruebas existentes de esos módulos siguen verdes. Regresión funcional completa en QA **pendiente** |

## 5. Evidencia de pruebas
Ejecutadas localmente (solo archivos puntuales, 1 worker, `nice`; **no** la suite completa — ver restricciones del VPS): `drafts.test.ts`, `documents.test.ts`, `review.test.ts`, `documents/route.test.ts`, `stage3.routes.test.ts`, `migration-*.test.ts`, `logistics-ui.test.tsx`, `evidence-upload-ui.test.tsx`, `i18n-keys.test.ts`: todas verdes (nuevas: 7 en `drafts.test.ts` + 7 de subida/lista, 7 de UI, 6 estáticas de migración). No hay prueba de ruta específica para `…/[id]/draft` (la autorización es la de `authorize()`, ya cubierta para rutas hermanas, y la del RPC está en el SQL). `supabase/ci/order-voucher-drafts-test.sql` **no se ha ejecutado todavía**: lo corre CI sobre una base desechable (paso añadido a `migrations.yml`). Resultado de CI: ver la PR.

## 6. QA — bloqueo (aislamiento NO demostrado)

Verificado solo con lecturas (`docker ps`, `docker network ls`, variables sin valores):
- No hay ningún QA corriendo. Los stacks `parity-qa-*`, `call03b2-qa-*`, `qa115-*`, `search01-*` están `Exited`.
- `parity-qa` contiene una copia de datos reales de clientes (nota previa del proyecto) ⇒ no es utilizable para sembrar/probar.
- El Supabase vivo (`supabase-db`, `wacrm-app-1`) es producción y comparte host; `supabase-spa-*` es otro proyecto. El host está con carga ~9 (4 CPU).

Por la instrucción “si no se demuestra el aislamiento, detener operaciones que puedan modificar datos”: **no se creó ninguna base ni contenedor, no se ejecutó ninguna migración ni prueba funcional contra datos**. La verificación contra Postgres real queda en CI (runner desechable de GitHub, datos sintéticos). **Las pruebas funcionales en navegador y de concurrencia en dos sesiones requieren un entorno QA aislado autorizado** (propuesta: stack desechable con datos sintéticos, p. ej. el patrón del workflow `ord-cancel-ui-qa.yml`).

## 7. Riesgos residuales
1. Solapamiento con la pila F3 (guard y 3 CHECK redefinidos) — rebasar migración si cambia.
2. Carrera enviar/eliminar probada solo por diseño y por el orden de bloqueos, no ejecutada en dos sesiones.
3. Archivos de borradores eliminados conservados (provisional): riesgo de datos de otro cliente subidos por error; **pendiente** definir plazo de retención y eliminación segura. Acceso solo vía URL firmada de corta duración y roles existentes; los `discarded` no se listan ni se firman.
4. Un borrador creado antes del embalaje queda congelado (§1.4-5).
5. Sin distinción creador/validador (§1.3).
6. El `ADD CONSTRAINT` revalida `order_documents` (tabla pequeña; bloqueo breve) — aplicar en ventana tranquila.
7. `tsc`/suite completa no se ejecutaron en el VPS; dependen de CI.
8. `ko.json` no se actualizó (el catálogo `OrderLogistics` solo se valida en es/en).

## 8. Plan de rollback
1. Redesplegar la imagen previa (`wacrm-app:orders-ui-1719cfd0`); es compatible con la BD nueva (nunca lee `draft`/`discarded`).
2. Si además se revierte la BD: `docs/orders/voucher-drafts/ROLLBACK.sql` (conserva el historial moviendo `draft`/`discarded` a `rejected`, remapea eventos, restaura CHECK y elimina las 4 funciones; el guard se restaura desde la migración `20261204000003`). Nada se borra.
2. Si además se revierte la BD: `docs/orders/voucher-drafts/ROLLBACK.sql`, **probado en CI** sobre una base desechable (`scripts/qa/voucher-drafts/verify-rollback.sh`): conserva el historial moviendo `draft`/`discarded` a `rejected`; los eventos conservan id, fecha, documento y actor, y el tipo original queda en `detail.rolled_back_from`; restaura los CHECK y elimina las 4 funciones. El guard queda con las reglas de borrador (inertes: ya no puede existir una fila `draft`/`discarded`). Nada se borra. Se ejecuta como `supabase_admin`, dueño de las tablas (en producción `postgres` no es superusuario ni miembro de ese rol).

## 9. Recomendación

**NO-GO para producción en este momento; GO para continuar a revisión de código y QA aislado.** Condiciones para pasar a evaluación de GO: (a) CI verde incluido el SQL, (b) entorno QA aislado autorizado con datos sintéticos y recorrido funcional + carrera, (c) decisión del responsable sobre §1.3, §1.4-5 y la retención del archivo, (d) rebase contra la pila F3 si corresponde. Producción permanece intacta.
