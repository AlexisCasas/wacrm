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
| Nuevo voucher, otra guía, envío escrito a mano | `identifier_conflict`: no se sobrescribe |
| Nuevo voucher con datos incompletos | `identifiers_missing` / `identifiers_invalid`: la guía vigente se conserva |
| Misma guía en otro pedido no anulado de la cuenta (envío no detenido o voucher validado) | `guide_in_use`: no se elige |
| Envío detenido, o entregado con guía distinta | `tracking_closed`: no se reactiva |
| Anulado / finalizado / entregado manualmente | No se registra |
| (solo histórico) pedido ocultado de la lista | `list_excluded` |
| (solo histórico) otro voucher pendiente con guía distinta | `voucher_conflict` |

Origen nuevo: `identifier_source = 'voucher_auto'`. Evento nuevo: `auto_registration_skipped` (motivo + documento; uno por pedido, voucher y motivo).

## 5. Comportamiento ante errores

* Exclusión esperada: la validación **se completa** y queda el evento `auto_registration_skipped` (no se registra evento para cuenta deshabilitada ni anulados).
* Fallo inesperado (persistencia, restricción, deadlock): **toda la validación se revierte** y el operador recibe error; nunca queda un voucher validado con el
  seguimiento perdido en silencio (QA14).
* La corrección que `correct_order_shipment_identifier` rechace aborta la validación (`shipment_correction_failed`).

## 6. Cambios SQL y archivos

* `supabase/migrations/20261220000000_shalom_auto_register_validated_voucher.sql` (columna, 2 CHECK ampliados, 3 índices, 7 funciones, 2 triggers). No redefine
  funciones existentes ni toca filas. La versión `20261220000000` es posterior a `20261219000000` (última aplicada) y no colisiona con las `20261222*` de la línea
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
| 17 | Sin notificaciones duplicadas ni envíos reales | TS + `arrival-message` / `customer-message` existentes |
| 18 | Regresión embalaje | `shalom-h1-qa.yml` (`src/lib/orders/logistics`) |
| 19 | Regresión pagos | `shalom-h1-qa.yml` (`src/lib/orders/payments`) |
| 20 | Regresión tracking | `shalom-h1-qa.yml` (`src/lib/orders/shalom`) |
| 21 | Asociación posterior | SQL, TS. Nota: la base no permite validar sin asociar ni asociar después de validar; el caso real es asociar → validar, y los vouchers validados antes de H1 se recuperan por reconciliación |
| 22 | Respuesta tardía tras corrección | SQL, TS |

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
7. **Guía reemplazada por voucher incompleto o en conflicto:** la anterior sigue consultándose; solo queda el evento de omisión.
8. **Visibilidad de omisiones:** un pedido omitido sin envío y fuera de `ready_for_dispatch` no muestra la sección Shalom; las omisiones se revisan con el dry-run o en la auditoría. No hay UI nueva en H1.
9. **Guía manual errónea existente en producción:** no se toca; la reconciliación la reporta como `identifier_conflict`. Se corrige a mano cuando se autorice.
10. **Registro manual** (`register_order_shipment`) no valida guías repetidas entre pedidos; sin cambios en H1.
11. **Concurrencia anulación/revalidación:** en un caso extremo Postgres puede abortar una de las dos transacciones por deadlock; ambas quedan íntegras y se reintenta.

## 10. Despliegue (NO autorizado)

Bloqueado hasta completar H2. Orden propuesto: respaldo → aplicar la migración con el procedimiento oficial como dueño de las tablas → confirmar switch `FALSE` en
todas las cuentas → la aplicación solo necesita redeploy por la etiqueta i18n → verificar regresiones → (con H2 aprobado) dry-run → encender switch.

## 11. Rollback

1. Inmediato y sin cambios de esquema: `UPDATE public.order_shipment_settings SET shalom_auto_register_from_voucher = FALSE;`
2. Retirar el código SQL: `scripts/ops/shalom-h1/ROLLBACK.sql` (conserva envíos, eventos, columna, vocabularios e índices).
3. Detener envíos ya creados es una decisión aparte, con supervisor (`stop_order_shipment`).

## 12. Dependencias H2 (compuerta de activación)

Endurecimiento basado en Inkaclick v23; protección ante HTTP 503 `shalom_rate_limited` (hoy se clasifica como `server_error`); circuit breaker persistente;
`Retry-After`; recuperación progresiva; trazabilidad de request id; seguridad del lote ante fallos internos; verificación de propiedad del polling entre
Inkaclick y WACRM; prevención de notificaciones duplicadas entre ambos.
