# Bandeja de candidatos de recuperación — Fase 3 · F3-UI-02

Base `6ab2d95c` (#213, validado: CI, Migrations e integración en SUCCESS). Reutiliza F3-04A (`20261214000000`) sin cambiarla. **No hay migración nueva.**
**Nada aplicado ni desplegado; apagada por defecto** (`recovery_candidate_settings.identification_enabled` y el interruptor de incidencias de la cuenta). **Solo consulta: apartar candidatos está DESHABILITADO.**

## 1. Qué es (y qué no)

Un candidato es un pedido marcado para una **revisión interna**. No es un producto revendible, no reserva nada y no autoriza recuperar, revender, devolver ni cancelar (no hay inventario ni verificación física, F3-04A sección 0).
La pantalla no identifica candidatos (no llama a `identify_recovery_candidates`: no hay botón, ruta ni cron para crearlos).

## 2. Pantalla `/logistics-audit/candidates` (enlace desde Auditoría logística)

- Tabla: pedido (cliente y referencia), motivo (`no_pickup`, `cancellation_review`), ubicación, **estado de revisión** (`identified` = pendiente, `dismissed` = apartado, `superseded` = ya no aplica), bloqueos y fecha.
- Filtros por estado y motivo; búsqueda por referencia del pedido (8+ hex) **o nombre del cliente** (2+ caracteres); «Cargar más» por cursor; estados de carga, vacío, vacío con filtros, error con reintento, deshabilitado y sin permiso.
- Panel de detalle: contexto del pedido (producto, destino, estado logístico, voucher, envío, seguimiento, recojo), guía enmascarada, evidencia registrada (**solo categorías y fechas**), bloqueos al identificar y **bloqueos de ahora**, solicitud de cancelación tardía vinculada (motivo, quién, incidencia AUD-12) e historial (identificación; apartado o cierre automático, con quién y por qué).
- Sin importes, pagos, teléfono ni datos personales: la evidencia guardada incluye indicadores financieros que **nunca salen del servidor** (se devuelven solo diez claves de categorías y fechas).

## 3. Rutas

| Ruta | Uso |
|---|---|
| `GET /api/orders/recovery-candidates` | lista (cliente del usuario, RLS), filtros, cursor `(identified_at, id)` |
| `GET /api/orders/recovery-candidates/[id]` | detalle; usa `service_role` solo para `recovery_candidate_blockers` (función de solo lectura que solo `service_role` puede ejecutar), con la cuenta de la sesión y el pedido del candidato visible |
| `POST /api/orders/recovery-candidates/[id]/dismiss` | apartar: solo logistics y supervisor **y** solo con `RECOVERY_CANDIDATES_DISMISS_ENABLED=true` (apagado por defecto; ver sección 5) |

Todas con sesión, cuenta y actor tomados de la sesión; el POST exige mismo origen + JSON (antes de leer la sesión) y límite de ritmo.

## 4. Permisos

| Quién | Acceso |
|---|---|
| Logística y Supervisor (rol de cuenta agente o superior) con ambos interruptores | consulta |
| Comercial, sin área, espectador, otra cuenta, interruptores apagados | 403 |

## 5. Apartar un candidato: deshabilitado

Quién puede apartar un candidato (y con qué motivo mínimo) es una pregunta pendiente de Keyler (F3-04A sección 6, D05). Por eso:

1. Decisión del dueño del producto (2026-12-04): `DISMISS_AUTHORIZED_AREAS` (`service.ts`) = `logistics` y `supervisor`, las mismas áreas que la base de datos ya deja actuar sobre incidencias. Comercial nunca. Apartar solo dice "no relevante": **no** es la decisión D05 (quién autoriza cancelaciones o reventas), que sigue pendiente.
2. `RECOVERY_CANDIDATES_DISMISS_ENABLED=true` es el segundo seguro y **está apagado por defecto**: un despliegue no activa el descarte hasta que alguien lo encienda. Sola no concede nada. Siguen siendo obligatorios sesión, cuenta, mismo origen (CSRF), RBAC, interruptor de la cuenta y la función de la base de datos, que vuelve a validar al actor.
3. Si falta cualquiera de los dos seguros el servidor responde 403 `dismiss_not_authorized` **antes de leer nada** ni llamar a la función; la pantalla muestra el botón deshabilitado con la explicación. Si lo permite (`permissions.dismiss`), la pantalla muestra el formulario (motivo obligatorio, máx. 300) y envía solo el motivo. Repetir el mismo descarte (misma persona, mismo motivo) responde `changed: false`; el doble clic se evita con el estado `busy`.
4. La idempotencia es la de F3-04A: misma persona y mismo motivo = `changed: false`; cualquier otro intento sobre una fila cerrada = 409.

## 6. Lo que NO hace

No identifica, no reserva, no revende, no confirma pagos, no reembolsa, no anula, no cambia Shalom, no escribe al cliente, no activa detectores ni cron. El servicio lee ocho tablas con el cliente del usuario y llama a dos funciones; ninguna escribe salvo la de apartar, que está bloqueada.

## 7. Pruebas

- `src/app/api/orders/recovery-candidates/routes.test.ts`: acceso por rol, cuenta e interruptores; lista, filtros y búsqueda sin sintaxis de filtro; detalle (404 ajeno, evidencia permitida, bloqueos actuales, historial); apartar rechazado con la variable activada y sin ella, CSRF y ritmo; y el **mecanismo** probado autorizando un área solo durante el test.
- `src/components/orders/recovery-candidates/*.test.ts(x)`: flujo en jsdom, estados, detalle, botón deshabilitado sin envíos, catálogo es/en y contrato estático (lista vacía en código, doble cerrojo, ningún llamador de identificar).
- `supabase/ci/recovery-candidates-ui-test.sql` (PostgreSQL desechable en Actions): lecturas exactas de la pantalla por rol y cuenta comparadas con la verdad del propietario, el navegador no escribe ni llama a funciones, bloqueos actuales, y el contrato del apartado sin cambios de negocio.
- El guardián de F3-04A «ningún llamador» pasa a exigir **un solo** llamador (el servicio de la bandeja), nunca de identificar, y ninguno en `scripts/`.

## 8. Pendiente

Quién puede apartar y con qué motivo (D05); D03, D04, D13; R1 y R4; si D+16 o D+20 define al candidato; qué productos son revendibles. F3-04B/C no se inician. No hay capturas visuales (sin navegador ni Docker en este servidor).
