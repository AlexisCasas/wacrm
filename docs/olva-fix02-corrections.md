# OLVA-FIX-02 — Correcciones de errores humanos en seguimiento manual (Olva / otras agencias)

Estado: **candidato en PR borrador. No desplegado. No aplicado a producción. Todos los flags nuevos apagados por defecto.**
Base: OLVA-FIX-01 (PR #268, `24c7f0e2`) sobre RELEASE-03 (`37db656f`). Alcance: solo pedidos en modo `manual`; Shalom, pagos, vouchers, búsqueda DNI y Flows no se tocan.

## 1. Auditoría del modelo actual

| Pieza | Hallazgo | Consecuencia para FIX-02 |
|---|---|---|
| `order_manual_carrier_documents` (…0002) | Boletas de transporte; sin estado, sin borrado; `UNIQUE(account, request_key)`; sin columna “retirada”. | El retiro debe ser un registro aparte, no un UPDATE ni un DELETE. |
| `order_manual_carrier_receipt_dispatches` (…0009) | Libro de envíos por boleta: `claimed/sending/sent/failed/uncertain`; resolución manual (…0010), interrupción (…0011), reclamo abandonado (…0012). | “Envío abierto/incierto” = `claimed/sending/uncertain`; “enviada” = `sent`. Se usan tal cual. |
| `order_manual_carrier_packaging` (…0003/0005/0007/0016) | **PK `(account, order)`**: una sola fila por pedido; `status` ∈ `packing/processed/finalized`; **`order_manual_packaging_dispatches` tiene FK a esa fila sin cascade**. | No se puede borrar/recrear la fila. El reinicio debe mutar la misma fila (nuevo estado `restarted`) y abrir un ciclo nuevo en el mismo registro. |
| `start_manual_carrier_packaging` | Rechaza cualquier fila existente con otra boleta (`packaging_already_started`). | Se reemplaza (mismo contrato) para aceptar `restarted` y rechazar boletas retiradas. |
| `order_manual_packaging_evidence` (…0223-0003) | Fotos sin referencia al ciclo; el envío exige `evidence_id` explícito (nunca “la última”). | Una foto es del ciclo vigente si `created_at >= packaging.started_at`; las anteriores son historial. Sin migrar datos. |
| `order_manual_packaging_dispatches` (…0004/0005/0006) | Una clave `(account, order, request_key)`; reclamo reutiliza la fila si falló (`attempt+1`); `already_sent` bloquea un 2.º envío. Solo `uncertain` tiene resolución (RPC, sin endpoint). | Claves de ciclos anteriores deben quedar “retiradas”; un envío `sent` reemplazado debe poder marcarse sin reescribirlo. |
| Candado | `order_logistics_lock(order)` = `pg_advisory_xact_lock(hash('order_logistics:'||order))`; todas las RPC manuales lo toman. | Las nuevas RPC lo toman igual → serializan con envío, resolución, estado y mutación de modo. |
| Permisos | `order_logistics_actor` (service-role RPC): `logistics`/`supervisor`, `account_role ∈ owner/admin/agent`, flag `logistics_mvp_enabled`. Supervisor-only: `profiles.operational_role='supervisor'` (como `transition_manual_carrier_status`/reopen). RLS de lectura: `order_logistics_access`. Escritura solo por service-role vía rutas con sesión. | Se replica exactamente: cuenta/usuario/rol salen de la sesión; la BD repite los controles. |
| Flags | Ruta POST: `WRITE_ENABLED` + flag propio antes de `authorize()`; test estático `manual-carrier-route-gates.test.ts` obliga a listar cada POST. | Dos rutas POST nuevas con flags propios; el test se amplió. |
| UI | `NEXT_PUBLIC_*` (build) + flag de servidor independiente; `manual-carrier-error-messages.ts` mapea códigos a texto sin IDs. | Mismo patrón; mensajes nuevos en el mismo archivo. |
| `manual-status` GET | Rechaza (503) cualquier estado desconocido. | Mapea `restarted → pending` y expone `open_dispatch`/`template_sent`/`restarted`. |

Brechas conocidas **no** corregidas aquí (documentadas como riesgo): un envío de plantilla en `claimed/sending` abandonado no tiene endpoint de cancelación (solo `uncertain` se resuelve por RPC); mientras exista, el reinicio queda bloqueado (comportamiento seguro).

## 2. Diseño funcional y técnico

### A. Retirar boleta
- Tabla **`order_manual_carrier_document_withdrawals`** (inmutable: trigger bloquea UPDATE/DELETE): documento, pedido, `request_key`, usuario, rol, motivo (1–500, sin control), `was_sent`, `supervisor_reviewed`, fecha. `UNIQUE(account, document)` y `UNIQUE(account, request_key)`.
- RPC `withdraw_manual_carrier_document(account, actor, order, document, request_key, reason, ack_sent)` (service-role, `SECURITY DEFINER`, lock por pedido):
  1. actor Logística/Supervisor, motivo obligatorio, modo manual, boleta del pedido;
  2. idempotente por boleta y por clave (clave de otra boleta → `request_key_conflict`);
  3. envío `claimed/sending/uncertain` → `dispatch_unreconciled` (bloquea también al Supervisor);
  4. boleta en uso por embalaje `packing/processed/finalized` → `receipt_in_use`;
  5. boleta **enviada**: Logística → `supervisor_review_required`; Supervisor sin confirmación → `sent_acknowledgement_required`; con confirmación se registra (`was_sent`) y **el mensaje ya enviado no se deshace ni el envío se edita**.
- Defensa en profundidad con triggers: no se puede reclamar un envío de una boleta retirada (`document_withdrawn`) ni seleccionarla para embalaje (`receipt_withdrawn`), venga de donde venga.
- Archivo físico y registros de envío intactos; `GET manual-carrier-documents` devuelve `documents` (solo activas, con `sent/open`) y `withdrawn_documents` (historial). Se puede subir una boleta nueva con el flujo existente.

### B. Reiniciar embalaje
- Estado nuevo `restarted` (= “antes del embalaje”) en la **misma fila**; `start_manual_carrier_packaging` lo reabre con boleta nueva y `started_at` nuevo (ciclo nuevo).
- Tablas inmutables **`order_manual_packaging_restarts`** (quién, cuándo, por qué, estado previo, boleta previa, quién/cuándo inició, fotos históricas, si había mensaje enviado) y **`order_manual_packaging_dispatch_supersessions`** (marca de envío reemplazado).
- RPC `restart_manual_carrier_packaging(account, actor, order, request_key, reason, ack_sent)`:
  - sin plantilla enviada (`packing`): Logística o Supervisor, motivo obligatorio;
  - `claimed/sending/uncertain` → `dispatch_unreconciled` (concilie primero; `failed` no bloquea);
  - `processed` (plantilla enviada): **solo Supervisor + confirmación + flag propio**; el envío queda `sent` (solo se marca *reemplazado*); un envío nuevo es un acto deliberado aparte;
  - `finalized` → `reopen_required` (usar primero el reabrir existente del Supervisor);
  - el pago (`order_logistics`, vouchers, envíos Shalom) no se lee ni se escribe.
- Fotos: no se borran; solo las de ciclo vigente se listan (`evidence`), envían o aceptan como cabecera (`historical_evidence` aparte, visibles como historial). Imposible reutilizarlas por accidente (filtro en el origen de cabecera + lista + UI).
- Claves: `claim_manual_packaging_dispatch` (reemplazo mínimo, mismo contrato) devuelve `request_key_retired` si la clave pertenece a un ciclo anterior al último reinicio; el envío TypeScript también rechaza claves de envíos reemplazados. `already_sent` ignora los envíos reemplazados.
- Candado de modo (`prevent_mode_change_after_manual_packaging`) sigue vigente tras el reinicio.

### C. Rutas y UI
- `POST …/manual-carrier-documents/[documentId]/withdraw` (flags `WRITE` + `RECEIPT_WITHDRAW`), `POST …/manual-packaging/restart` (flags `WRITE` + `PACKAGING_RESTART`; confirmar mensaje enviado exige además `PROCESSED_RESTART`), `GET …/manual-corrections` (solo lectura, con nombres e historial).
- UI: menú por boleta (“Retirar boleta”), diálogo de confirmación con “Motivo de corrección” obligatorio y casilla de reconocimiento si ya se envió; botón “Reiniciar embalaje” en la sección de embalaje; mensajes de éxito/rechazo en el estilo de `manual-carrier-error-messages.ts` (sin IDs); historial visible de boletas retiradas y reinicios. Públicos (build): `NEXT_PUBLIC_WACRM_MANUAL_CARRIER_RECEIPT_WITHDRAW_ENABLED`, `…_PACKAGING_RESTART_ENABLED`, `…_PROCESSED_RESTART_ENABLED`.

### Atomicidad, idempotencia, concurrencia
Cada operación = una RPC = una transacción bajo `order_logistics_lock`. Repetir con la misma clave devuelve `changed:false`; la unicidad por boleta/clave cubre carreras. Un envío en vuelo y un reinicio se serializan: o gana el envío (el reinicio de Logística se rechaza) o gana el reinicio (el envío no puede reclamar).

## 3. Matriz de permisos × estados

Leyenda: ✅ permitido · ⛔ rechazado (código) · 🔒 requiere Supervisor.

| Operación | Estado del pedido/boleta | Logística | Supervisor | Comercial / otra cuenta / anónimo |
|---|---|---|---|---|
| Retirar boleta | sin envío, no usada | ✅ | ✅ | ⛔ 403/404 |
| | envío `claimed/sending/uncertain` | ⛔ `dispatch_unreconciled` | ⛔ `dispatch_unreconciled` | ⛔ |
| | enviada (`sent`) | ⛔ `supervisor_review_required` | 🔒 ✅ con confirmación (`sent_acknowledgement_required` sin ella) | ⛔ |
| | usada por embalaje activo | ⛔ `receipt_in_use` | ⛔ `receipt_in_use` | ⛔ |
| | ya retirada | ✅ `changed:false` | ✅ `changed:false` | ⛔ |
| Reiniciar embalaje | `packing`, sin envío | ✅ | ✅ | ⛔ |
| | `packing`/`restarted` con dispatch abierto/incierto | ⛔ `dispatch_unreconciled` | ⛔ `dispatch_unreconciled` | ⛔ |
| | `processed` (plantilla enviada) | ⛔ `supervisor_review_required` | 🔒 ✅ con confirmación + flag propio | ⛔ |
| | `finalized` | ⛔ `reopen_required` | ⛔ `reopen_required` (reabrir antes) | ⛔ |
| | `restarted` / sin iniciar | ⛔ `manual_packaging_not_started` | idem | ⛔ |
| Cualquiera | pedido Shalom / sin modo manual | ⛔ `manual_mode_required` | ⛔ | ⛔ |
| Cualquiera | flag de servidor apagado | ⛔ 403 `*_not_enabled` | ⛔ | ⛔ |

## 4. Migraciones (aditivas)
- `20261224000000_manual_receipt_withdrawal.sql`: función append-only compartida, tabla de retiros (RLS, solo SELECT), triggers de guarda, RPC de retiro.
- `20261224000001_manual_packaging_restart.sql`: `restarted` en el CHECK de estados, tablas de reinicios y reemplazos (RLS, append-only), reemplazo compatible de `start_manual_carrier_packaging` y `claim_manual_packaging_dispatch`, RPC de reinicio.
- Sin DELETE/TRUNCATE/DROP TABLE; no se modifica ninguna migración existente. Registradas en `supabase/release/other-carriers-migration-manifest.json` (`post_release_migrations`). Orden: 000000 → 000001.

## 5. Plan de despliegue y rollback (NO ejecutar sin autorización expresa)
1. Backup lógico fresco y verificado de producción (tablas `order_manual_*` + `order_confirmations`).
2. Imagen candidata construida en GitHub (no en el VPS) y verificada (SHA, plataforma, sin secretos).
3. Aplicar las 2 migraciones en orden, en transacción, con los flags de servidor **apagados** (la imagen actual `olva-paypending-dni-37db656f` es compatible: tabla/estado nuevos son ignorados; `restarted` solo aparece tras usar la función).
4. Desplegar la imagen con los flags de corrección apagados; verificar Shalom, boletas, embalaje y envío existentes.
5. Activar primero `RECEIPT_WITHDRAW`, observar; luego `PACKAGING_RESTART`; `PROCESSED_RESTART` al final y solo si el negocio lo aprueba.
- **Rollback de flags** (inmediato): apagar los tres flags → los endpoints responden 403; datos intactos.
- **Rollback de imagen**: volver a la imagen anterior. Compatible hacia atrás solo si **no hay filas en `restarted`** (la imagen anterior rechazaría `manual_status_inconsistent` esos pedidos): antes de revertir, consulta `SELECT order_id FROM order_manual_carrier_packaging WHERE status='restarted'` y reabre esos pedidos con `start_manual_carrier_packaging`.
- **Rollback de esquema**: no se borra nada; las tablas nuevas pueden quedar. Si hiciera falta, restaurar las dos funciones reemplazadas desde `20261222000003`/`20261222000006` (solo con `restarted` vacío).

## 6. Riesgos y matriz GO / NO-GO
| Riesgo | Mitigación | Residual |
|---|---|---|
| Reemplazo de `start_manual_carrier_packaging` y `claim_manual_packaging_dispatch` | Mismo contrato/firma/grants; cambios mínimos; suites SQL y E2E de RELEASE-03 y FIX-01 siguen en el CI de este PR | Medio-bajo |
| Envío de plantilla `claimed/sending` abandonado bloquea el reinicio | Bloqueo seguro por diseño; reconciliar por RPC existente/SQL | Operativo |
| Reinicio de pedido Procesado puede confundir al cliente (2 mensajes) | Solo Supervisor + confirmación + flag propio apagado; la UI y el historial lo dicen | Negocio |
| Fotos por ciclo se deducen de `started_at` | Sin migración de datos; fotos previas a la 1.ª activación siguen vigentes | Bajo |
| Rollback de imagen con pedidos `restarted` | Consulta previa + reabrir (ver §5) | Bajo |
| Rate limits por usuario en rutas nuevas | 10/min | Bajo |

| Criterio | GO si | NO-GO si |
|---|---|---|
| CI del PR | Todos los pasos verdes en el SHA a desplegar | Cualquier fallo o paso omitido |
| SQL `manual-corrections-test` + verify | PASS | Fallo |
| E2E fases F y G + regresión Shalom/FIX-01 | PASS | Fallo |
| Backup + imagen | Verificados | Faltan |
| Flags | Los 3 apagados al desplegar | Alguno encendido por defecto |
| Autorización | Explícita del propietario | Ausente |

## 7. Pruebas (ver sección “Evidencia CI” al final)
Pruebas del encargo → dónde se cubren: 1 retiro antes de envío (F1, SQL A2–A3); 2 reemplazo (F2); 3 envío incierto bloquea retiro (F3, SQL A5); 4 Supervisor para enviadas (F4, F11, SQL A6); 5 reiniciar sin plantilla (F5, SQL B1–B2); 6 fotos históricas (F5, unit evidence, SQL B2); 7 reinicio bloqueado con envío incierto (F6, SQL B4); 8 permisos (F8, SQL A8/B7, verify-manual-corrections); 9 repeticiones y concurrencia (F9, SQL idempotencia); 10 regresión Shalom completa (vitest `shalom`/`logistics`/`payments`, E2E OLVA-INT-04, fases A/B/C, F8 Shalom control). Fase G: flags apagados.

## 8. Flags: qué controla cada variable (todos APAGADOS por defecto)

| Variable | Tipo | Qué habilita | Estado en el despliegue base |
|---|---|---|---|
| `WACRM_MANUAL_CARRIER_RECEIPT_WITHDRAW_ENABLED` | servidor (runtime) | `POST …/manual-carrier-documents/[id]/withdraw` (retirar boleta) | **sin definir** → la ruta responde 403 |
| `WACRM_MANUAL_CARRIER_PACKAGING_RESTART_ENABLED` | servidor (runtime) | `POST …/manual-packaging/restart` (reiniciar embalaje) | **sin definir** → 403 |
| `WACRM_MANUAL_CARRIER_PROCESSED_RESTART_ENABLED` | servidor (runtime) | además, reiniciar un pedido ya *Procesado* (solo Supervisor + confirmación) | **sin definir** → 403 |
| `NEXT_PUBLIC_WACRM_MANUAL_CARRIER_RECEIPT_WITHDRAW_ENABLED`, `…_PACKAGING_RESTART_ENABLED`, `…_PROCESSED_RESTART_ENABLED` | público (se fija al **construir** la imagen) | muestra el menú «Retirar boleta» y el botón «Reiniciar embalaje» | **no incluidos en la imagen candidata** → la UI de correcciones no existe en el bundle |

Además de estos, las rutas exigen el `WACRM_MANUAL_CARRIER_WRITE_ENABLED` ya vigente. La lectura del historial (`GET …/manual-corrections`) no escribe nada.
Activar correcciones después del cutover requiere (1) una imagen reconstruida con los `NEXT_PUBLIC_…` correspondientes y (2) las variables de servidor del cuadro; el usuario decide ambos pasos. Esta imagen **no activa nada**. Con la UI incluida y los flags de servidor apagados, la interfaz explica que la función aún no está habilitada y no cambia nada (fase G).

## 9. Compatibilidad de esquema con la imagen de producción (24c7f0e2)

Prueba aislada (job `compat`, base de datos desechable, datos sintéticos): se arranca Supabase **solo con las migraciones de producción**, se cargan 200 000 filas sintéticas en `order_manual_carrier_packaging`, y después:

1. **Bajo contención** (otra transacción mantiene un bloqueo en la tabla): la migración 20261224000001 falla en pocos segundos por `lock_timeout=3s` y **no deja ningún cambio parcial** (instantánea idéntica a la inicial).
2. **Aplicación con los límites de producción** (`lock_timeout=3s`, `statement_timeout=60s`) de las dos migraciones; se mide el tiempo de cada una sobre la tabla cargada (incluye `DROP/ADD CONSTRAINT` con validación completa).
3. **Firmas sin cambio**: `start_manual_carrier_packaging(uuid,uuid,uuid,uuid)` y `claim_manual_packaging_dispatch(uuid,uuid,uuid,text,text,text)` conservan argumentos, tipo de retorno, `SECURITY DEFINER`, permisos y `search_path`; una sola sobrecarga de cada una.
4. **Re-ejecutable**: dos aplicaciones adicionales de ambas migraciones no cambian nada.
5. **El código de producción (24c7f0e2) contra el esquema migrado**: se construye 24c7f0e2 y se ejecutan sus fases E2E A, B y C (con WhatsApp simulado) sobre la base ya migrada.
6. **Recuperación**: ver sección 10.

Implicación operativa: las migraciones se aplican **antes** del cambio de imagen y un rollback de imagen deja el SQL nuevo sin problema. La única combinación no soportada: si se usó «Reiniciar embalaje» (filas `restarted`) y luego se vuelve a la imagen 24c7f0e2, esa imagen no conoce ese estado; por eso la recuperación SQL **se niega a ejecutarse** mientras existan filas `restarted`, y con los flags apagados no pueden aparecer.

## 10. SQL de recuperación (`supabase/release/olva-fix02-rollback.sql`, no es migración)

Restaura las definiciones previas de `start_manual_carrier_packaging` (de 20261222000003) y `claim_manual_packaging_dispatch` (de 20261222000006) con sus permisos, y el `CHECK` `manual_carrier_packaging_status_check` = `('packing','processed','finalized')`. **Conserva** las tablas aditivas, los triggers de guarda y las funciones de retiro/reinicio (sin `DROP`). Se niega (`FIX02_ROLLBACK_REFUSED`) si hay filas `restarted`. Uso:

```bash
PGOPTIONS='-c lock_timeout=3s -c statement_timeout=60s' psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -f supabase/release/olva-fix02-rollback.sql
```

Probado en la base desechable: rechazo con una fila `restarted`, restauración exacta (hash del cuerpo, permisos y `CHECK` idénticos a la línea base) y re-aplicación posterior de FIX-02. El mismo archivo viaja en el artefacto del candidato.
