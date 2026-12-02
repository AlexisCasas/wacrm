# Candidatos a recuperación o reventa — Fase 3 · F3-04A (identificación)

Base `74fdfbce` (#200). Migración `supabase/migrations/20261214000000_recovery_candidates.sql`.
**No aplicada en ningún sitio; apagada por defecto; sin ruta, pantalla, cron ni ejecución automática. El SQL no se ha ejecutado hasta que `Migrations` lo pruebe.**

## 0. Lo que esto NO es (léase primero)

- **Un candidato potencial NO equivale a un producto revendible.** Es un pedido que merece una revisión interna, nada más.
- **No existe inventario ni control de stock** en el sistema, y **no hay verificación física de la mercancía en destino**. Nada de lo registrado dice que el producto exista, esté íntegro o sea vendible.
- **No autoriza** recuperar, revender, devolver, reservar ni cancelar. No reserva mercancía, no ejecuta reventas, no aplica devoluciones.
- **El día D+16 es un umbral técnico de revisión, no una autorización comercial.** Es el mismo criterio de F3-02A («15 días completos y se evalúa desde el 16»).
- **Las decisiones financieras y de autorización dependen de Keyler** (D03, D04, D05, D13; sección 6). Esta etapa no inventa ninguna.
- **Los riesgos de anulación y pagos detectados en F3-03A siguen sin corregirse** (sección 7).
- No modifica pedidos, pagos, envíos, incidencias, alertas, notificaciones ni mensajes, y no crea ninguno. No da acceso nuevo a Comercial.

## 1. Arquitectura

| Pieza | Qué es |
|---|---|
| `recovery_candidate_settings` | Interruptor por cuenta, `identification_enabled` **apagado** por defecto. |
| `recovery_candidates` | Una fila por **base** de identificación: cuenta, pedido, envío, versión de guía, episodio de destino, motivo, ubicación, versión de reglas, evidencia (solo categorías y fechas), bloqueos, estado. |
| `identify_recovery_candidates(cuenta, actor, pedido, ahora)` | Una llamada explícita por pedido. Solo `service_role`. Cierra como `superseded` lo que ya no se sostiene y registra lo que se sostiene ahora. |
| `dismiss_recovery_candidate(cuenta, actor, candidato, motivo, ahora)` | Un revisor aparta un candidato («no relevante»). Solo `service_role`. |
| `recovery_candidate_blockers(cuenta, pedido)` | Lectura de los bloqueos **actuales**. Solo `service_role`. |
| `recovery_candidates_add(...)` | Escritor interno; nadie puede llamarlo directamente. |

- **Actor:** el mismo control de incidencias (`logistics_incidents_actor`): Logística o Supervisor con rol de agente o superior, y el interruptor de incidencias encendido. Comercial y espectadores quedan fuera.
- **Lectura:** las filas las leen quienes leen incidencias (Logística / Supervisor); otra cuenta y Comercial no ven nada.
- **Sin efectos:** la función no hace `INSERT/UPDATE/DELETE` sobre ninguna tabla existente; solo escribe en `recovery_candidates`. La prueba lo comprueba con una huella de pedidos, pagos, logística, documentos, envíos y su historial, alertas, mensajes, cancelaciones, solicitudes, incidencias, conversaciones y notificaciones antes y después de cada llamada.

## 2. Reglas de identificación

**Motivo A — `no_pickup` (no recojo Shalom).** Se reutiliza la evaluación de F3-02A (`shalom_no_pickup_evaluate(cuenta, 16)`), sin necesidad de encender su detector. Exige a la vez: envío Shalom en destino, seguimiento **activo**, llegada **fiable** (fecha de Shalom en formato inequívoco), guía **no ambigua** (no cambiada tras haber llegado), Shalom con una respuesta correcta **en o después de D+16**, y que no haya dudas de entrega.

**Motivo B — `cancellation_review` (revisión de cancelación).** Hay una solicitud de cancelación tardía **abierta** (F3-03A: su incidencia `AUD-12` no está resuelta).
- `location = in_transit` mientras la guía no ha llegado a destino: **es una revisión de cancelación y la mercancía no se considera disponible en destino.**
- `location = at_destination` solo si Shalom dice que está en destino **y** la llegada es fiable y no ambigua.

## 3. Exclusiones (no se genera candidato)

| Código | Cuándo |
|---|---|
| `cancelled` | El pedido está anulado. |
| `picked_up` | Entregado por Shalom, recogido o entregado a mano. |
| `closed` | Pedido finalizado. |
| `tracking_stopped` | Seguimiento detenido. |
| `no_shipment` | No hay envío (por ejemplo, solo voucher). |
| `not_shalom` | El transportista no es Shalom (hoy una restricción de tabla ya lo impide). |
| `no_reliable_date` | La llegada no tiene fecha fiable (formato dudoso, o solo la observó WACRM). |
| `guide_change_ambiguous` | La guía cambió después de haber llegado a destino. |
| `delivery_ambiguous` | Shalom fechó una entrega sin marcar el pedido como entregado. |
| `not_due`, `awaiting_confirmation` | Aún no es D+16, o Shalom no ha respondido desde entonces. |
| `no_open_request` | (Motivo B) no hay solicitud abierta. |

La respuesta de la función incluye `excluded` con el código por motivo, para que quien revise sepa por qué no hay candidato.

## 4. Estados, identidad e idempotencia

- **Estados mínimos:** `identified` → `dismissed` (un revisor lo aparta; no dice nada del pedido) o `superseded` (la base dejó de sostenerse). Ambos son finales. Ninguna otra columna de una fila cambia nunca (disparador de guarda; sin borrado si el historial del pedido está protegido).
- **`superseded` por:** `cancelled`, `closed`, `picked_up`, `tracking_stopped`, `guide_changed`, `left_destination`, `new_episode`, `location_changed`, `request_closed`, `basis_changed`.
- **Identidad de la base:** cuenta + pedido + motivo + versión de guía + episodio de destino + ubicación (+ solicitud, en B). Un índice único parcial garantiza **una fila viva por base**. Una base `dismissed` sigue ocupándola (la respuesta del revisor se respeta); una `superseded` no, así que si la base vuelve (otro episodio, seguimiento reanudado) se identifica de nuevo.
- **Idempotencia transaccional:** candado por pedido, candado de seguimiento del pedido y fila del pedido en `FOR SHARE` (mismo orden que F3-03A y la anulación), y solo entonces se lee. Repetir la llamada devuelve la misma fila (`created: false`). Sin solicitud ni clave de petición: la idempotencia es natural, por base.
- **Nuevo episodio de destino / guía corregida:** el candidato anterior se cierra y, si la base nueva se sostiene, se registra otro. La corrección de guía **no reinicia el plazo**: sigue la regla de F3-02A.

## 5. Bloqueos (instantánea al identificar)

Todo candidato guarda `blockers`; **siempre** incluye `business_rules_pending`. Además:

| Bloqueo | Cuándo |
|---|---|
| `unreconciled_payment` | Hay un pago todavía en estado `recorded` (sin conciliar). |
| `cancellation_unapproved` | Hay una solicitud de cancelación abierta: nadie la aprueba todavía (F3-03B). |
| `refund_possible` | Hay dinero confirmado **y** una solicitud abierta. |

**«Devolución pendiente» no se puede modelar hoy:** el único marcador de devolución, `order_cancellations.refund_required`, existe después de una anulación, y esos pedidos están excluidos. Se usa `refund_possible` como señal prudente. La instantánea **no es una autorización**: cualquier operación posterior debe volver a leer `recovery_candidate_blockers()`.

No se usan como reglas automáticas: pago completo, producto revendible ni costo de transporte (no hay datos ni aprobación de negocio).

## 6. Dependencias de Keyler (no inventadas)

| ID | Pregunta | Estado |
|---|---|---|
| D03 | Adelanto: devolver total o parcial, aplicar a otra compra o retener; quién registra y autoriza. | pendiente |
| D04 | Recuperación física o reventa en destino; qué evidencia hace falta. | pendiente |
| D05 | Quién solicita, verifica y aprueba (Comercial, Logística, Supervisor); excepciones y límites. | pendiente |
| D13 | Quién asume flete, retorno y almacenaje. | pendiente |
| Nuevas | ¿Basta D+16 o se espera a D+20 («en abandono»)? ¿Puede ser candidato un pedido pagado por completo? ¿Qué productos son revendibles y cómo se sabe qué hay en destino sin inventario? ¿Quién puede apartar («dismiss») un candidato y con qué motivo mínimo? | pendientes |

Sin D03, D04, D05 y D13 **no** se implementan reserva, reventa, devolución ni autorización (F3-04B, F3-04C y F3-03B).

## 7. Riesgos que permanecen (de F3-03A, sin corregir aquí)

1. Logística puede anular al instante un pedido ya despachado o en agencia si no hay pagos confirmados.
2. Confirmar, anular y corregir pagos no comprueban la anulación; un pago sin confirmar permite anular sin Supervisor y confirmarlo después, con `refund_required = false`.
3. La entrega manual tampoco comprueba la anulación.
4. La exportación a hojas e InkaClick no reciben la anulación.
5. Anular no cierra la incidencia `AUD-12`; cerrarla no aprueba nada.

**De este incremento:** `identify_recovery_candidates` reutiliza la evaluación de F3-02A, que recorre los envíos de la cuenta en cada llamada (es una llamada explícita por pedido, sin cron; hay que medirlo antes de automatizar). Compatibilidad con #188: solo choca en el manifiesto de migraciones.

## 8. Pruebas (en el PostgreSQL desechable de GitHub Actions)

- `supabase/ci/recovery-candidates-test.sql`: apagado por defecto, roles y cuentas, plazos (antes de D+16, D+15, D+16 sin respuesta, D+16 respondido), repetición e idempotencia, cada exclusión, motivo B en tránsito y en destino, solicitud cerrada, anulación posterior, nuevo episodio, guía corregida, recogido después, bloqueos, descarte, forma de las filas y ausencia de efectos.
- `supabase/ci/recovery-candidates-concurrency.sh`: dos identificaciones simultáneas, identificación contra anulación e identificación contra entrega, en sesiones independientes.
- `Migrations` reaplica la migración dos veces antes de la prueba.

## 9. Siguiente

F3-04B (reserva) y F3-04C (reventa efectiva) **no se inician**: dependen de D03, D04, D05 y D13, y de que exista algún control de inventario. Antes de activar nada conviene un cambio aparte que cierre los riesgos de anulación y pagos de la sección 7.
