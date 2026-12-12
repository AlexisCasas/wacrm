# OLVA-FIX-02 — Correcciones en seguimiento manual (Olva / otras agencias)

Estado: **candidato en PR borrador (#270). No desplegado. No aplicado a producción. Flags de corrección sin definir (apagados).**
Base de producción verificada: imagen `wacrm-app:olva-errmsg-24c7f0e2` (rev `24c7f0e2`). Esta rama contiene `24c7f0e2` y solo añade FIX-02.

## 0. Alcance (exactamente tres cambios)

1. **Retirar y reemplazar una boleta logística equivocada** (Logística/Supervisor, motivo obligatorio, la original y su historial se conservan).
2. **Reiniciar un embalaje manual iniciado por error**, mientras **no** se haya enviado la plantilla (Logística/Supervisor, motivo obligatorio, las fotos anteriores quedan como historial).
3. **Mostrar la agencia logística correcta en Pedidos confirmados** (lista y detalle) cuando el seguimiento sea manual (Olva u otra agencia).

Fuera de alcance (retirado en esta revisión): reabrir pedidos ya *Procesados* (plantilla enviada), «Procesado/restart con confirmación», retiro de claves de envío antiguas y cualquier cambio a las funciones SQL existentes.
Shalom, pagos, vouchers, Inbox, búsqueda DNI, Flows y todo lo desplegado se conservan: no se modifica ningún archivo de esas áreas (guardia automática en CI).

## 1. Auditoría breve del modelo actual

| Pieza | Hallazgo | Consecuencia |
|---|---|---|
| `order_manual_carrier_documents` | Boletas sin estado ni borrado; `UNIQUE(account, request_key)`. | El retiro es un registro aparte; nada se borra ni se edita. |
| `order_manual_carrier_receipt_dispatches` | Libro de envíos por boleta (`claimed/sending/sent/failed/uncertain`). | «Enviada» e «incierta» salen de aquí; un envío incierto bloquea el retiro. |
| `order_manual_carrier_packaging` | **PK `(account, order)`**: una fila por pedido; `order_manual_packaging_dispatches` apunta a esa fila sin cascada. | Un reinicio **no puede borrar** la fila: la mueve al estado `restarted` (= «antes del embalaje») y un nuevo ciclo la reabre. |
| `order_manual_packaging_evidence` | Fotos sin referencia al ciclo; el envío exige `evidence_id` explícito. | Foto vigente = `created_at >= packaging.started_at`; las anteriores son historial y nunca se envían. |
| `order_logistics_lock` / `order_logistics_actor` | Candado por pedido y control de rol/cuenta en cada RPC. | Las RPC nuevas los reutilizan: atómicas, idempotentes y serializadas con envío/estado. |
| `order_tracking_modes` | `tracking_mode` y `manual_agency_name` por pedido (RLS por cuenta). | La agencia efectiva sale de aquí; `order_confirmations.agency` (comercial) no se toca. |

## 2. Diseño

**A. Retirar boleta** — `POST …/manual-carrier-documents/[id]/withdraw` → RPC `withdraw_manual_carrier_document`. Reglas: manual, motivo 1–500, un envío `claimed/sending/uncertain` bloquea (`dispatch_unreconciled`), boleta en uso por un embalaje activo bloquea (`receipt_in_use`), boleta ya enviada: Logística rechazada (`supervisor_review_required`), Supervisor con confirmación explícita (el mensaje enviado no se deshace). Idempotente por clave. Trigger de guarda: una boleta retirada no puede enviarse ni elegirse para embalar aunque se evite la API.

**B. Reiniciar embalaje** — `POST …/manual-packaging/restart` → RPC `restart_manual_carrier_packaging`: solo con ciclo `packing`, sin envío abierto/incierto y **sin plantilla enviada** (`template_already_sent`: Procesado/Finalizado se rechazan). Registra quién/cuándo/por qué/boleta previa/fotos históricas y deja la fila en `restarted`. El nuevo ciclo se abre con el flujo de siempre («Iniciar embalaje» con una boleta vigente): la ruta `start` llama a la RPC nueva `reopen_manual_carrier_packaging`, que solo actúa sobre filas `restarted`.

**C. Agencia efectiva** — una sola consulta agregada por página a `order_tracking_modes` (RLS + `account_id`). Manual: «Seguimiento: Olva» (principal) + «Agencia comercial: Shalom» (secundaria, solo si difiere). Shalom o sin registro: igual que hoy. Si la lectura falla: «—» (nunca una agencia posiblemente errónea).

## 3. Matriz de permisos × estados

Leyenda: ✅ permitido · ⛔ rechazado (código) · 🔒 requiere Supervisor.

| Operación | Estado | Logística | Supervisor | Comercial / otra cuenta / anónimo |
|---|---|---|---|---|
| Retirar boleta | sin envío, no usada | ✅ | ✅ | ⛔ 403/404 |
| | envío `claimed/sending/uncertain` | ⛔ `dispatch_unreconciled` | ⛔ idem | ⛔ |
| | enviada (`sent`) | ⛔ `supervisor_review_required` | 🔒 ✅ con confirmación | ⛔ |
| | usada por embalaje activo | ⛔ `receipt_in_use` | ⛔ idem | ⛔ |
| Reiniciar embalaje | `packing`, sin envío | ✅ | ✅ | ⛔ |
| | envío abierto/incierto | ⛔ `dispatch_unreconciled` | ⛔ idem | ⛔ |
| | `processed`/`finalized` (plantilla enviada) | ⛔ `template_already_sent` | ⛔ idem | ⛔ |
| | sin iniciar / ya `restarted` | ⛔ `manual_packaging_not_started` | ⛔ idem | ⛔ |
| Cualquiera | pedido Shalom / sin modo manual | ⛔ `manual_mode_required` | ⛔ | ⛔ |
| Cualquiera | flag de servidor apagado | ⛔ 403 `*_not_enabled` | ⛔ | ⛔ |

## 4. Qué cambia y por qué (archivo por archivo)

**Migraciones (2, aditivas)**
- `20261224000000_manual_receipt_withdrawal.sql`: tabla nueva `order_manual_carrier_document_withdrawals` (append-only, RLS lectura, sin permisos de escritura directa), función de solo-anexar, RPC `withdraw_manual_carrier_document`, y **dos triggers de guarda** sobre tablas existentes (`receipt_dispatches`, `packaging`) que solo rechazan boletas retiradas.
- `20261224000001_manual_packaging_restart.sql`: tabla nueva `order_manual_packaging_restarts` (append-only), RPC `restart_manual_carrier_packaging`, RPC `reopen_manual_carrier_packaging` y **un único cambio a un objeto existente**: el `CHECK manual_carrier_packaging_status_check` admite además `'restarted'`. **No se reemplaza ninguna función existente** (`start_manual_carrier_packaging` y `claim_manual_packaging_dispatch` quedan idénticas; el CI compara su hash).
- `supabase/release/other-carriers-migration-manifest.json` y `release-manifest.test.ts`: registran las dos migraciones como posteriores al release (el test exige la lista exacta y los checksums).

**API / librerías**
- Nuevos: rutas `withdraw`, `restart`, `manual-corrections` (GET lectura), `manual-carrier-corrections.ts` (+test), `manual-carrier-route-gates.test.ts` (+2 líneas: el test obliga a registrar cada POST manual).
- `manual-packaging/start/route.ts`: si la función existente responde «ya iniciado» para una fila `restarted`, llama a `reopen_manual_carrier_packaging`; además responde 409 `receipt_withdrawn` (antes un 500) si la boleta está retirada. Necesario para que el nuevo ciclo use el flujo existente sin tocar SQL existente.
- `manual-status/route.ts`: `restarted → pending` (sin esto el endpoint devolvería 503 «inconsistente») y expone `restarted`. Una línea de lógica.
- `manual-carrier-documents.ts` (lista): `documents` contiene solo boletas vigentes (+ `sent`/`open` por boleta) y `withdrawn_documents` el historial. Necesario para ocultar las retiradas de las opciones activas.
- `manual-carrier-receipt-send.ts`: pre-chequeo 409 `document_withdrawn` antes de reclamar el envío (el trigger ya lo impediría, pero con un error claro y sin tocar el libro).
- `manual-packaging-evidence.ts` (+test): fotos del ciclo vigente vs historial; el encabezado de la plantilla solo acepta fotos del ciclo vigente. Para pedidos no reiniciados el comportamiento es idéntico (toda foto es posterior a `started_at`).
- `manual-packaging-send.ts`: **sin cambios** (revertido a `24c7f0e2`).
- `manual-carrier-error-messages.ts`: mensajes nuevos (sin IDs) en el mismo archivo.
- `src/app/api/orders/confirmed/route.ts`, `list-tracking-agency.ts`, `agency-presentation.ts`, `confirmed-orders-types.ts`, `confirmed-orders-workspace.tsx` (+tests), `messages/es.json`, `messages/en.json`: agencia efectiva (3 claves de texto). Una consulta por página, nada por fila.

**UI**: `manual-carrier-documents-preview.tsx` (menú «Retirar boleta», confirmación, «Motivo de corrección», historial) y `manual-packaging-qa.tsx` («Reiniciar embalaje», historial). Solo visibles con los flags públicos de construcción, que la imagen candidata **sí** incluye (la acción sigue rechazada con 403 mientras los flags de servidor estén sin definir).

## 5. Flags (se encienden en el MISMO cutover; decisión del usuario: un único despliegue con las tres correcciones operativas)

| Variable | Tipo | Qué habilita | Despliegue base |
|---|---|---|---|
| `WACRM_MANUAL_CARRIER_RECEIPT_WITHDRAW_ENABLED` | servidor | `POST …/withdraw` | se define `=true` en el cutover (hoy sin definir → 403) |
| `WACRM_MANUAL_CARRIER_PACKAGING_RESTART_ENABLED` | servidor | `POST …/manual-packaging/restart` | se define `=true` en el cutover (hoy sin definir → 403) |
| `NEXT_PUBLIC_WACRM_MANUAL_CARRIER_RECEIPT_WITHDRAW_ENABLED`, `…_PACKAGING_RESTART_ENABLED` | público (se fija al construir) | muestra el menú y el botón | **compilados `=true`** en la imagen candidata (declarados en el `Dockerfile`, ARG/ENV, por defecto `false`) |

Además rige el `WACRM_MANUAL_CARRIER_WRITE_ENABLED` actual. La activación **ya no es posterior: forma parte del cutover blue/green**. Líneas exactas de `.env.local` = las dos flags de servidor `WACRM_MANUAL_CARRIER_RECEIPT_WITHDRAW_ENABLED=true` y `WACRM_MANUAL_CARRIER_PACKAGING_RESTART_ENABLED=true`, junto a la existente `WACRM_MANUAL_CARRIER_WRITE_ENABLED`. `RECEIPT_SEND` y `SEND` siguen **sin definir** (ninguna prueba o documento las activa). Desactivación = quitar esas dos líneas y recrear con la misma imagen. Procedimiento en `docs/olva-fix02-activation.md` (copia `ACTIVATION.md` en el artefacto); **no ejecutado**, requiere GO expreso. La **agencia efectiva** (punto 3) no usa flag: es lectura y queda activa con la imagen.

## 6. Despliegue y rollback (NO ejecutar sin autorización expresa)

1. Preflight: producción sigue en `24c7f0e2`; respaldo reciente de BD.
2. Aplicar las 2 migraciones **antes** del cambio de imagen, con `lock_timeout=3s` y `statement_timeout=60s` (probado en CI).
3. Cambiar la imagen a `olva-fix02-<sha8>` y, en el MISMO cutover, con las dos flags de servidor de corrección encendidas en `.env.local` (las dos públicas de UI ya van compiladas); verificar sin enviar mensajes; verificar Shalom, boletas, embalaje, envío y la agencia en Pedidos confirmados.
4. Rollback de imagen: volver a `24c7f0e2`; el SQL nuevo puede quedarse (compatible, probado). Rollback de SQL: `supabase/release/olva-fix02-rollback.sql` (restaura el `CHECK`; conserva las tablas aditivas).

## 7. Compatibilidad con la imagen de producción (job `compat` del CI)

Base desechable con **solo** las migraciones de producción, 200 000 filas sintéticas en `order_manual_carrier_packaging`, y: (1) migración bajo contención → falla rápido por `lock_timeout` sin cambios parciales; (2) aplicación con los límites de producción, con tiempos; (3) funciones existentes idénticas (firma, permisos, configuración **y hash del cuerpo**); (4) re-ejecución idempotente; (5) el código de producción (24c7f0e2, construido en el job) pasa sus fases E2E A, B y C contra el esquema ya migrado; (6) el SQL de recuperación se niega con una fila `restarted`, restaura el `CHECK` exacto y FIX-02 se puede volver a aplicar.
Única combinación no soportada: usar «Reiniciar embalaje» y luego volver a `24c7f0e2` mientras haya filas `restarted` (esa imagen no conoce ese estado); el SQL de recuperación se niega en ese caso y con los flags apagados no pueden existir.

## 8. Riesgos y matriz GO / NO-GO

| Riesgo | Mitigación | Dueño |
|---|---|---|
| Migración bloquea `order_manual_carrier_packaging` | `DROP/ADD CONSTRAINT` breve; prueba de contención y de 200 k filas en CI; `lock_timeout=3s` | Operaciones |
| Retirar una boleta ya enviada confunde al cliente | Solo Supervisor + confirmación; el mensaje no se deshace; historial visible | Negocio |
| Envío de plantilla abandonado en `claimed/sending` bloquea el reinicio | Bloqueo seguro; sin endpoint de cancelación (fuera de alcance) | Producto |
| Volver a la imagen anterior con filas `restarted` | Flags apagados en el despliegue; recuperación SQL se niega mientras existan | Operaciones |
| UI de correcciones ausente en la imagen | Decisión explícita; activar = nueva imagen | Producto |

| Criterio | GO | NO-GO |
|---|---|---|
| CI + QA aislado + compat en verde sobre el SHA final | sí | alguno falla |
| Producción sigue en `24c7f0e2` | sí | cambió la base |
| Respaldo reciente y migraciones con límites de producción | sí | falta |
| Flags de corrección sin definir en el despliegue | sí | alguno activo |

## 9. Evidencia de validación (el SHA exacto y los run ids se reportan en el PR y en `manifest.txt` del artefacto)

El workflow «OLVA-FIX-02 isolated QA» debe terminar con **todos** sus pasos en `success` sobre el SHA validado (el job `candidate` solo corre si `qa` y `compat` pasan y contiene el `SOURCE_SHA` en su `manifest.txt`):

- **Guardas del diff**: migraciones añadidas = exactamente las 2 de FIX-02, ninguna existente modificada; sin cambios en Shalom, pagos, vouchers, DNI ni Flows; ningún flag de corrección activado fuera de QA; ledger de migraciones verificado.
- **SQL**: esquema y permisos (`verify-*`), flujo manual existente, `manual-corrections-test.sql` (retiro, reinicio, reapertura, permisos, append-only, concurrencia de claves, Shalom intacto) y `verify-manual-corrections.sql`.
- **Unitarias y regresión**: `shalom`, `logistics`, `payments`, manual-carrier (gates, evidencia, mensajes, correcciones, agencia efectiva) y componentes de logística / Pedidos confirmados.
- **E2E** (Postgres/Storage/Auth reales, WhatsApp simulado): fases A, B, C (regresión), **F** (12 pruebas: retiro, reemplazo, envío incierto, boleta enviada, reinicio, fotos históricas, Procesado rechazado, permisos, concurrencia, interfaz y **F12: agencia efectiva en lista y detalle, escritorio y móvil, con capturas**), **G** (flags de servidor apagados: rechaza sin cambiar nada) y regresión OLVA-INT-04 / Shalom / entre cuentas.
- **Sin WhatsApp duplicado**: las fases F, G y la regresión contabilizan las llamadas al simulador de Meta (envío con la misma clave = una sola; carreras envío vs reinicio = ningún mensaje extra).
- **Compat** (job `compat`): ver sección 7, con tiempos de migración y recuperación.
- **Imagen (job `image`)**: la imagen de producción lleva la URL/anon key de Supabase de producción compiladas (`NEXT_PUBLIC_SUPABASE_*`) y por eso no puede ejecutarse contra la base desechable. El CI construye con el **mismo `Dockerfile` y SHA** dos «gemelas» que solo difieren de la candidata en los 4 valores públicos de conexión (Supabase loopback, URL del sitio, idioma): **twin+** (con las dos flags de UI) y **twin−** (sin ellas), las ejecuta como **contenedores** y comprueba: marcadores de la UI de correcciones en los chunks de cliente (los `NEXT_PUBLIC_*` son build-args inlineados en `.next/static`; la etapa final no los conserva en `Config.Env`), **twin−**: sin menú «Retirar boleta» ni botón «Reiniciar embalaje» aun con flags de servidor encendidas (fase N); **twin+**: fases A, B, C (regresión), **G** (UI visible, 403 explicado, nada cambia, historial de solo lectura), **F** (correcciones completas, roles, concurrencia, F12 escritorio y móvil) e INT-04 (Shalom, pagos, vouchers, entre cuentas, sin WhatsApp duplicado).
- **Candidato**: `wacrm-app:olva-fix02-<sha8>`, `linux/amd64`, construido en el runner, sin secretos ni flags de servidor, hash de configuración pública igual al de producción, con exactamente **9** flags públicas `NEXT_PUBLIC_WACRM_*` compiladas (las 7 actuales + `RECEIPT_WITHDRAW` y `PACKAGING_RESTART`) listadas en `compiled-public-flags.txt` y en `manifest.txt`, idénticas a las de la twin+ probada, marcadores de la UI de correcciones presentes en sus chunks de cliente (`client-chunk-markers.txt`), `SHA256SUMS`, copia de las 2 migraciones, del SQL de recuperación y de `ACTIVATION.md`. `DEPLOYED=false`.
- **Límite honesto**: el contenedor candidato en sí (con la URL de producción) no se ejecuta en CI; su equivalencia con la twin+ se demuestra por mismo Dockerfile/SHA, mismas flags públicas (mismos build-args, un único origen para la construcción y para `compiled-public-flags.txt`) y mismos marcadores en el bundle.
