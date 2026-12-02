# Pantalla de cancelaciones tardías — Fase 3 · F3-UI-01

Base `1a848023` (integración #212). Reutiliza `request_late_cancellation` (F3-03A, migración `20261213000000`) sin cambiarla.
**No hay migración nueva. Nada aplicado ni desplegado. La función sigue apagada por defecto** (`late_cancellation_settings.requests_enabled`
y el interruptor de incidencias de la cuenta).

## 1. Qué hace

Ruta `/logistics-audit/late-cancellations` (enlace «Cancelaciones tardías» en la cabecera de Auditoría logística):

1. Lista las solicitudes de la cuenta (pedido, situación, motivo, solicitante y área, fecha, incidencia AUD-12 con su estado y responsable);
   búsqueda por referencia del pedido (8+ hex) y «Cargar más» por cursor.
2. Busca pedidos **de la misma cuenta** por nombre del cliente o referencia (mínimo 2 caracteres, máximo 10 resultados).
3. Al elegir uno muestra su contexto: producto, destino, estado logístico, voucher, envío, seguimiento y recojo. **No muestra importes, pagos ni teléfono.**
4. Indica si puede pedirse revisión (vista previa) o por qué no: anulado, entregado/finalizado, «usar la anulación habitual» o «ya tiene una solicitud abierta».
5. Pide el motivo (1 a 300 caracteres) y registra la solicitud. Confirma con la referencia de la incidencia AUD-12 creada o reutilizada.

## 2. Rutas (todas con sesión, cuenta y actor tomados de la sesión)

| Ruta | Uso |
|---|---|
| `GET /api/orders/late-cancellations` | lista (cliente del usuario, RLS), paginación por `(created_at, id)`, `q` = referencia del pedido |
| `GET /api/orders/late-cancellations/orders?q=` | búsqueda de pedidos y contexto, solo lectura |
| `POST /api/orders/late-cancellations` | **única escritura**: `{ order_id, reason, request_key }` → `request_late_cancellation` con `service_role` en el servidor |

El POST exige mismo origen y JSON (`refuseCrossOrigin`, antes de leer la sesión), límite de 30 por minuto y por usuario, que el pedido sea visible para quien pide
(si no, 404) y nunca lee cuenta ni actor del cuerpo. El navegador no recibe `service_role`.

## 3. Permisos

| Quién | Acceso |
|---|---|
| Logística y Supervisor (rol de cuenta agente o superior) | ve la pantalla y registra solicitudes |
| Comercial, sin área, espectador | 403 en las tres rutas; sin facultades nuevas hasta decidir **D05** |
| Cuenta con el interruptor apagado o sin el módulo de logística | 403 `feature_disabled` |

La base de datos vuelve a decidir (actor, área, interruptores) y sigue siendo la fuente de verdad: la vista previa solo guía la pantalla.

## 4. Duplicados e idempotencia

- La pantalla genera **una clave por (pedido, motivo)**: doble clic o reintento tras perder la respuesta reenvían **la misma** clave (misma respuesta, `replayed`);
  otro motivo es otra clave. El servidor la guarda como `ui:<clave>`.
- Misma clave con otros datos: 409 `request_key_conflict`. Pedido con solicitud abierta: 200 `already_open` con la primera; no se crea otra. Con la incidencia resuelta por una
  persona se puede pedir de nuevo.

## 5. Lo que NO hace (y las pruebas lo comprueban)

No anula el pedido, no aprueba ni rechaza, no toca pagos ni devoluciones, no detiene ni altera Shalom, no cambia entregado/finalizado, no escribe al cliente, no dispara reventa ni reserva
ni candidatos. El servicio solo **lee** diez tablas y llama a una sola función; la pantalla no tiene ningún control de esas acciones. Los hechos que se muestran son estados y sí/no.

## 6. Pruebas

- `src/app/api/orders/late-cancellations/routes.test.ts`: acceso por rol/cuenta/interruptores, sesión, listas, filtros sin sintaxis de filtro, vista previa para cada situación, validaciones,
  404 de pedido ajeno, cuenta y actor de la sesión, errores sin filtrar mensajes, CSRF, límite de ritmo.
- `src/components/orders/late-cancellation/*.test.ts(x)`: flujo completo en jsdom, doble clic, reintento con la misma clave, errores comprensibles, estados bloqueados, catálogo es/en,
  contrato estático (una escritura, sin importar el servicio en el cliente).
- `supabase/ci/late-cancellation-ui-test.sql` (PostgreSQL desechable en Actions): lecturas exactas de la pantalla por rol y cuenta (comparadas con la verdad del propietario de las tablas),
  claves `ui:` hasta 80 caracteres, 300 y 301 caracteres, duplicados, reintentos, Comercial y espectador, función no invocable desde el navegador, nada de negocio cambia.
- Regresión: incidencias (bandeja, rutas, contrato F3-03A) y manifiesto de migraciones. El guardián de F3-03A que exigía «ningún llamador» ahora exige **uno solo** (el servicio de la pantalla) y ninguno en `scripts/`.

## 7. Pendiente

D05 (quién solicita, verifica y aprueba; si Comercial puede pedir), D03, D04, D13; R1 y R4. F3-03B (autorización y resolución) no se implementa. La incidencia se resuelve con la bandeja existente;
**cerrar no equivale a aprobar ni anula nada**. No hay captura visual automatizada (sin navegador ni Docker en este servidor).
