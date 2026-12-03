# WACRM-SHALOM-H1 — registro automático de guías desde el voucher validado

Estado: **implementado en rama, sin merge, sin despliegue y apagado por defecto.** Ningún entorno productivo fue modificado.

## 1. Decisión funcional aprobada

> Es suficiente que el voucher de Shalom esté validado y tenga identificadores correctos para que el pedido ingrese al seguimiento automático. El operador no
> realiza ninguna acción adicional después de validar el voucher. Espera que el sincronizador actualice los estados logísticos del pedido. No debe exigirse una
> transición manual a `ready_for_dispatch`.

Flujo: pedido confirmado → procesado → voucher validado → **registro automático en tracking** → consulta programada → actualización logística.

## 2. Causa raíz

Validar un voucher (`review_order_document`, único camino SQL que deja un voucher en `validated`) solo actualiza `order_documents` y `order_logistics`.
El único creador de `order_shipments` era `register_order_shipment`, que (a) solo se invoca desde el formulario manual de la sección Shalom y (b) rechaza todo
pedido cuyo estado logístico no sea `ready_for_dispatch` (`not_ready_for_dispatch`). No había ningún puente entre ambos: los pedidos validados y en `packing`
nunca llegaban al sincronizador, y el cron funcionaba correctamente sin tener guías que consultar.

## 3. Arquitectura

**Antes:** validar voucher → (fin) · operador completa embalaje → `ready_for_dispatch` → operador escribe la guía a mano → `order_shipments` → poller.

**Ahora (switch ON):** validar voucher → trigger sobre `order_logistics` → `order_shipments_apply_voucher` (única operación idempotente) → `order_shipments` → poller.
El embalaje y el registro manual siguen igual.

| Pieza | Función |
|---|---|
| `order_shipment_settings.shalom_auto_register_from_voucher` | Switch por cuenta, `FALSE` por defecto, sin UI. Compuerta de despliegue y apagado inmediato. |
| trigger `order_aa_voucher_tracking_lock` (BEFORE) | Toma el lock de pagos del pedido antes que los de fila (serializa con anulación, entrega manual y finalización). |
| trigger `order_logistics_voucher_tracking` (AFTER) | Se dispara cuando cambia el voucher validado del pedido; cubre cualquier camino de validación presente o futuro. |
| `order_shipments_classify_voucher` | Solo lectura. Decide qué pasaría con un pedido. |
| `order_shipments_apply_voucher` | Locks + clasificación + registro / corrección / auditoría. |
| `reconcile_shalom_voucher_shipments` | Reconciliación histórica (dry-run por defecto), por lotes, solo supervisor de la cuenta, ejecutable solo por `service_role` / dueño. |

Condiciones para registrar: pedido de la cuenta; voucher `validated` vigente; `shalom_number` (`^[0-9]{6,12}$`, sin espacios en los extremos) y `shalom_code`
(`^[A-Z0-9]{3,6}$`, en mayúsculas) tomados **solo de los datos revisados por la persona**, nunca del OCR crudo; `logistics_mvp_enabled` y
`shalom_tracking_enabled`; sin anulación, finalización vigente ni entrega manual; sin conflicto de guía. Vale en `voucher_validated`, `packing` y
`ready_for_dispatch`. El envío nace `active`, sin estado logístico, vencido para el siguiente tick; no se llama a Shalom durante la validación.

## 4. Reglas de integridad

| Caso | Resultado |
|---|---|
| Revalidar el mismo documento | Sin cambios (`changed=false`) |
| Nuevo voucher, misma guía | `already_tracked` |
| Nuevo voucher, otra guía, envío creado por voucher | `corrected`: reutiliza `correct_order_shipment_identifier` (`identifier_version+1`, respuestas en vuelo ignoradas, auditoría enmascarada) |
| Nuevo voucher, otra guía, envío escrito o corregido a mano | `identifier_conflict`: no se sobrescribe y la guía activa queda **suspendida** (§4.1) |
| Nuevo voucher con datos incompletos o mal formados | `identifiers_missing` / `identifiers_invalid`: no contradice nada; la guía vigente se conserva y sigue |
| Misma guía en otro pedido no anulado de la cuenta (envío no detenido o voucher validado) | `guide_in_use`: no se elige; si el pedido ya seguía otra guía, queda **suspendida** |
| Envío detenido, o entregado con guía distinta | `tracking_closed`: no se reactiva |
| Anulado / finalizado / entregado manualmente | No se registra |
| (solo histórico) pedido ocultado de la lista | `list_excluded` |
| (solo histórico) otro voucher pendiente con guía distinta | `voucher_conflict` |

Origen nuevo: `identifier_source = 'voucher_auto'`. Evento nuevo: `auto_registration_skipped` (motivo + documento; uno por pedido, voucher y motivo).

### 4.1 Suspensión reversible de una guía cuestionada (OBS01)

`order_shipments.suspended_at / suspended_reason / suspended_document_id`. **No es un estado terminal ni un `tracking_state`**: se conservan estado, último estado
logístico, episodio, versión e historial. Mientras dura:

* no hay consultas (`next_poll_at`, claim y lease en NULL; la respuesta en vuelo se descarta como `claim_lost`) y “actualizar ahora” se rechaza (`suspended`);
* no se crean alertas de destino, aviso de 15 días ni abandono, y los avisos ya pendientes no se reclaman (se conservan intactos);
* no puede iniciarse ni pasar a envío ningún mensaje al cliente (llegada, 15 días, voucher).

Termina sola cuando (a) se corrige la guía (`identifier_version + 1`) o (b) se valida un voucher que coincide con la guía activa; detener o entregar también la
limpia. Eventos `tracking_suspended` / `tracking_resumed`. Los plazos siguen contando desde la llegada real: al reanudar, una alerta o aviso ya vencido puede
generarse en el siguiente tick. Solo la validación **en vivo** suspende; la reconciliación histórica únicamente informa. Un mensaje que ya estaba en `sending`
en el instante de la suspensión termina su ciclo.

Alcance: PR-04 no permite validar otro voucher en `packing` / `ready_for_dispatch` (`order_locked`), así que la contradicción en vivo ocurre mientras el pedido
sigue en `voucher_validated`. No se suspende la guía de **otro** pedido por un voucher ajeno que la repita: ese voucher queda como `guide_in_use`.

### 4.2 Indicador para el operador (OBS02)

La sección Shalom del pedido muestra “Seguimiento pendiente” y el motivo (`identifiers_missing`, `identifiers_invalid`, `guide_in_use`,
`eligible_register` = validado antes de activar, espera reconciliación) cuando hay voucher validado sin envío, con el switch encendido. Lo calcula
`order_voucher_tracking_pending` (solo lectura, mismo permiso que el panel). El formulario manual mantiene su regla (`ready_for_dispatch`). Con datos correctos
no aparece nada ni se pide ninguna acción. Una guía suspendida muestra su propio aviso y cuenta como “requiere atención” en la lista. No hay indicador en la
lista para pedidos sin envío.

### 4.3 Guías duplicadas (OBS03)

`order_shipments_guide_in_use` es la única definición; el trigger `order_shipments_zz_unique_guide` la aplica a **todo** escritor (registro manual, corrección
manual, automatización), bajo el mismo advisory lock por cuenta + guía. El manual recibe `409 guide_in_use`. Solo rige con el switch de la cuenta encendido
(apagado = comportamiento anterior). No es retroactiva: duplicados ya existentes no se tocan. Si la guía figura por error en el voucher validado de otro pedido,
hay que reemplazar ese voucher antes.

### 4.4 Registro anticipado en packing (OBS04)

Probado: un solo aviso de llegada y uno de 15 días por episodio aunque se repitan consultas y evaluaciones; entregado sin pago **no** finaliza; pagado sin entrega
**no** finaliza; el transportista nunca completa el embalaje.

**Decisión comercial pendiente (no se modificó):** la regla vigente de PR-06 finaliza un pedido *pagado + entregado por Shalom* aunque el embalaje no se haya
cerrado (queda en `packing`). Antes de H1 ese caso no podía darse porque no existía envío antes de `ready_for_dispatch`. Opciones: aceptarlo (la entrega física
prueba que salió) o exigir embalaje completo para finalizar. Requiere decisión del dueño antes de activar.

## 5. Comportamiento ante errores

* Exclusión esperada: la validación **se completa** y queda el evento `auto_registration_skipped` (no se registra evento para cuenta deshabilitada ni anulados).
* Fallo inesperado (persistencia, restricción, deadlock): **toda la validación se revierte** y el operador recibe error; nunca queda un voucher validado con el
  seguimiento perdido en silencio (QA14).
* La corrección que `correct_order_shipment_identifier` rechace aborta la validación (`shipment_correction_failed`).

## 6. Cambios SQL y archivos

* `supabase/migrations/20261220000000_shalom_auto_register_validated_voucher.sql` (4 columnas, CHECKs, 3 índices, funciones y triggers de registro, suspensión y
  duplicados). **Redefine 4 funciones existentes** (`claim_shipment_messages`, `evaluate_pickup_day15`, `evaluate_destination_alerts`,
  `evaluate_pickup_abandonment`) añadiendo solo una condición `suspended_at IS NULL` (líneas marcadas `H1`). No modifica filas. Cualquier línea futura que
  redefina esas funciones debe conservar la condición.
* `supabase/release/migration-manifest.json`: entrada en `patch_migrations`, estado `pending`.
* `scripts/ops/shalom-h1/{PAUSE,RESUME}.sql`
* La versión `20261220000000` es posterior a `20261219000000` (última aplicada) y no colisiona con las `20261222*` de la línea
  de otros transportistas; al unir líneas, `order_shipment_events_type_check` se reconstruye desde el vocabulario vigente.
* `scripts/ops/shalom-h1/reconcile.sh`, `scripts/ops/shalom-h1/ROLLBACK.sql`
* `supabase/ci/shalom-auto-register-test.sql`, `scripts/qa/shalom-h1/{run-sql,verify-concurrency}.sh`
* `src/lib/orders/shalom/voucher-auto-register.qa.test.ts`
* `.github/workflows/migrations.yml` (pasos H1), `.github/workflows/shalom-h1-qa.yml` (nuevo)
* `messages/en.json`, `messages/es.json` (etiqueta del evento; `ko.json` no tiene esa sección)

## 7. Matriz QA

| QA | Caso | Dónde |
|---|---|---|
| 01 | Voucher válido / pedido en packing → registro | SQL, TS, concurrencia (histórico) |
| 02 | Voucher no validado | SQL |
| 03 | Validación repetida | SQL, TS |
| 04 | Número / código incompletos | SQL |
| 05 | Corrección de identificadores | SQL, TS |
| 06 | Anulado | SQL, concurrencia (validar vs anular) |
| 07 | Finalizado / cerrado | SQL |
| 08 | Validaciones concurrentes | concurrencia |
| 09 | Otra cuenta | SQL |
| 10 | Dry-run histórico sin escrituras | SQL (huella), script en transacciones `READ ONLY` |
| 11 | `ready_for_dispatch` compatible | SQL |
| 12 | Tracking deshabilitado | SQL |
| 13 | Validación de carga masiva | SQL, TS (no existe validación en bloque: la carga es masiva y cada voucher se valida) |
| 14 | Fallo de persistencia | SQL |
| 15 | Vouchers contradictorios | SQL, concurrencia |
| 16 | Respuesta simulada actualiza estado | SQL, TS |
| 17 | Sin notificaciones duplicadas ni envíos reales | TS + SQL (OBS04) + `arrival-message` / `customer-message` existentes |
| 18 | Regresión embalaje | `shalom-h1-qa.yml` (`src/lib/orders/logistics`) |
| 19 | Regresión pagos | `shalom-h1-qa.yml` (`src/lib/orders/payments`) |
| 20 | Regresión tracking | `shalom-h1-qa.yml` (`src/lib/orders/shalom`) |
| 21 | Asociación posterior | SQL, TS. Nota: la base no permite validar sin asociar ni asociar después de validar; el caso real es asociar → validar, y los vouchers validados antes de H1 se recuperan por reconciliación |
| 22 | Respuesta tardía tras corrección | SQL, TS |
| OBS01 | Suspensión y recuperación | SQL, UI |
| OBS02 | Indicador de pendiente | SQL, TS, UI |
| OBS03 | Duplicados manual / automático, cuentas, carrera | SQL, TS, concurrencia (F) |
| OBS04 | Packing sin duplicados ni finalización indebida | SQL |
| Switch | Apagar no detiene envíos; PAUSE / RESUME | SQL (ejecuta los scripts reales) |

## 7.1 Fallos de CI del primer envío (eb1f3cd4) y su causa

| Fallo | Causa | Corrección |
|---|---|---|
| CI: 2 pruebas de `release-manifest` | La migración nueva no estaba en el manifiesto | Entrada en `patch_migrations`; entradas previas intactas |
| Migrations: QA07 | La expectativa omitía el motivo (`tracking_stopped:manual`) | Expectativa corregida |
| Integración: 18 pruebas (Shalom y pagos) | El aviso de llegada nace con `next_attempt_at = now()` real y las pruebas reclaman con un reloj simulado fijo (01/12/2026 15:00Z), ya pasado | Fixture `arrival-clock.ts` alinea la fila al reloj simulado; no cambia ninguna regla productiva |
| Integración: 1 prueba (tick día 15) | Fixture anterior a la compuerta `SHALOM_CUSTOMER_MESSAGES_ENABLED` | La prueba fija la variable y la restaura |

Reproducción sobre la base `893f4a5c` sin H1, en un stack desechable de Actions
([run 47121284557](https://github.com/AlexisCasas/wacrm/actions/runs/47121284557)): pruebas originales **19 fallidas, 44 aprobadas**; mismas fuentes con solo los
fixtures corregidos **63/63**. Diagnóstico: `next_attempt_at` = reloj real; `claim` con `p_now` simulado reclama 0 y con reloj real 1. Los fallos de permisos
(`42501`) e idempotencia eran consecuencia de `claimed: 0`: pasan con el fixture.

## 8. Reconciliación histórica

No ejecutada en producción. Se autoriza **después de H2**. La cifra de la auditoría (73 vouchers) es referencial; el mecanismo no la asume.

```bash
DATABASE_URL=... bash scripts/ops/shalom-h1/reconcile.sh --account <uuid> --actor <uuid-supervisor>
```

Sin `--apply` corre en transacciones `READ ONLY` y deja un JSONL (pedido, resultado, documento, guía **enmascarada**, marca `before_list_cutoff` para pedidos
anteriores al corte de visibilidad de la lista). Procedimiento propuesto tras H2: dry-run → revisar conflictos con el operador → encender el switch → `--apply` en
lotes pequeños (`--batch 5 --max-batches 1` primero) → dry-run de comprobación. Aplicar es idempotente y cada pedido va en su propia subtransacción (`error` +
SQLSTATE sin abortar el lote). **Encender el switch activa a la vez el registro en vivo.**

## 9. Riesgos y comportamientos que cambian con el switch encendido

1. **Capacidad:** con lote 5 cada 15 min el poller atiende ~20 consultas/hora; registrar decenas de guías satura la cola. Dimensionar en H2.
2. **Entrega manual:** un pedido con envío activo ya no admite “entregado manualmente” (`shalom_tracking_active`) salvo que un supervisor detenga el seguimiento.
3. **Estado visible:** el estado Shalom (en tránsito / en destino / entregado) tiene prioridad sobre “Procesado” en la lista, aunque el embalaje no haya terminado.
4. **Aviso de voucher Shalom:** el botón manual aparece también en pedidos en `packing`; puede duplicar la plantilla de “voucher validado” al cliente.
5. **Avisos de llegada:** los pedidos en `packing` quedan sujetos a las reglas existentes de aviso al cliente cuando la cuenta las tiene activas.
6. **Finalización:** pagado + entregado por Shalom finaliza el pedido aunque el embalaje no esté completo (regla existente, sin cambios).
7. **Voucher incompleto:** la guía anterior sigue consultándose (no la contradice); queda el evento de omisión.
8. **Visibilidad:** el indicador está en el detalle del pedido; el listado de omisiones de varios pedidos sigue siendo el dry-run.
9. **Guía manual errónea existente en producción:** no se toca; la reconciliación la reporta como `identifier_conflict`. Se corrige a mano cuando se autorice.
10. **Falsos positivos:** un voucher mal digitado que apunte a la guía de otro pedido suspende la guía propia hasta que se valide el correcto o se corrija.
11. **Concurrencia anulación/revalidación:** en un caso extremo Postgres puede abortar una de las dos transacciones por deadlock; ambas quedan íntegras y se reintenta.

## 10. Despliegue (NO autorizado)

Bloqueado hasta completar H2. Orden propuesto: respaldo → aplicar la migración con el procedimiento oficial como dueño de las tablas → confirmar switch `FALSE` en
todas las cuentas → la aplicación solo necesita redeploy por la etiqueta i18n → verificar regresiones → (con H2 aprobado) dry-run → encender switch.

## 11. Rollback

1. Detener **nuevos** registros: `UPDATE public.order_shipment_settings SET shalom_auto_register_from_voucher = FALSE;`
   **Esto no detiene los envíos ya registrados**: siguen consultándose y pueden generar los avisos configurados (probado en SQL).
2. Pausar de forma reversible los registrados automáticamente en una cuenta (sin consultas, alertas ni mensajes; historial intacto):
   `psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -v account=<uuid> -f scripts/ops/shalom-h1/PAUSE.sql`; deshacer con `RESUME.sql` (no libera guías cuestionadas).
   Revisar antes el resultado con `SELECT count(*) ... WHERE suspended_reason = 'operator_pause'`. Los mensajes ya en `sending` terminan.
3. Corte general de mensajes al cliente sin tocar la base: variable `SHALOM_CUSTOMER_MESSAGES_ENABLED` distinta de `true` (decisión operativa aparte).
4. Retirar el código SQL: `scripts/ops/shalom-h1/ROLLBACK.sql` (conserva envíos, eventos, columnas, vocabularios, índices y las protecciones de suspensión).
5. Terminar envíos es terminal y va aparte, con supervisor (`stop_order_shipment`). Apagar `shalom_tracking_enabled` pausa **todo** el tracking de la cuenta.

## 12. Dependencias H2 (compuerta de activación)

Endurecimiento basado en Inkaclick v23; protección ante HTTP 503 `shalom_rate_limited` (hoy se clasifica como `server_error`); circuit breaker persistente;
`Retry-After`; recuperación progresiva; trazabilidad de request id; seguridad del lote ante fallos internos; verificación de propiedad del polling entre
Inkaclick y WACRM; prevención de notificaciones duplicadas entre ambos.

## CI follow-up — 2026-12-03

At `3f2848e7`, the Shalom regression passed 270 tests (5 skipped), logistics 393 (1 skipped), and payments 134/134. H1 integration passed 4/5; the fifth and Typecheck failed because `correctShipment` was not imported. SQL QA reached the historical ready-for-dispatch fixture, which omitted the mandatory logistics version increment. This follow-up imports the existing service and increments the synthetic row version, preserving the production guard and all assertions. No production code or migration was changed. Full CI, concurrency and reconciliation still require a fresh successful run on the new HEAD. Activation remains blocked pending H2 and business approval.

### CI follow-up — missing logistics translations

At `4c6f0187`, Migrations, H1 integration QA, VOUCHER-DRAFTS-01 and ORD-CANCEL-UI-01 passed. CI passed 5,990 tests, skipped 556 and failed one catalogue assertion: `OrderLogistics.err` lacked `guide_in_use` and `suspended`. Both codes now have Spanish and English translations in the correct namespace; no test or operational logic was changed. Final acceptance still requires fresh CI on the new HEAD.
