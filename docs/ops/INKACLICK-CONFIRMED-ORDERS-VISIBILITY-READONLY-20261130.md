# WACRM — auditoría previa a limpieza visual de «Pedidos confirmados»

**Alcance estricto:** únicamente la lista `/confirmed-orders` de WACRM para la cuenta de WACRM asociada a Inkaclick. **NO operar la plataforma externa Inkaclick. NO eliminar ni modificar pedidos, chats, mensajes, contactos, pagos, envíos, documentos o estados.**

## Comportamiento aprobado

- Ocultar en `GET /api/orders/confirmed` los registros con `confirmed_at < 2026-11-29T05:00:00Z` (antes del **29/11/2026 00:00** de Lima).
- Mantener visibles los registros confirmados a partir de ese instante, incluyendo 29/11, 30/11 y días futuros.
- El corte es fijo, por cuenta, no móvil. Los pedidos existentes permanecen en la base de datos.
- Ningún cambio de otros endpoints, cron, búsquedas en Inbox, logística ni plataforma Inkaclick.

## GATE 1 — Solo lectura: identificar cuenta y contabilizar

**Identidad de la cuenta: PENDIENTE de confirmación por el propietario.** El nombre de la cuenta en `public.accounts` **no sirve como criterio**: no tiene por qué ser «Inkaclick». Identificar la cuenta por evidencia técnica y obtener la confirmación expresa del UUID antes de aplicar cualquier configuración.

Ejecutar en **la base de WACRM que utiliza la aplicación productiva**, con autorización explícita. No ejecutar en la base de Inkaclick. Ambos bloques son de solo lectura.

```sql
BEGIN TRANSACTION READ ONLY;

-- Candidatas: cuentas con configuración de pedidos. No expone datos personales.
SELECT s.account_id, s.enabled AS entrega_activada, s.logistics_mvp_enabled, count(o.id) AS pedidos
FROM public.order_integration_settings s
LEFT JOIN public.order_confirmations o ON o.account_id = s.account_id
GROUP BY s.account_id, s.enabled, s.logistics_mvp_enabled
ORDER BY pedidos DESC;

ROLLBACK;
```

Con el UUID **confirmado por el propietario**, contar (ejecutar con `psql -v account_id=<UUID>`):

```sql
BEGIN TRANSACTION READ ONLY;

SELECT CASE
         WHEN confirmed_at < TIMESTAMPTZ '2026-11-29 05:00:00+00' THEN 'ocultar_de_lista'
         WHEN confirmed_at < TIMESTAMPTZ '2026-12-01 05:00:00+00' THEN 'mantener_29_30_nov'
         ELSE 'mantener_desde_01_dic'
       END AS decision,
       count(*) AS cantidad, min(confirmed_at) AS primero_utc, max(confirmed_at) AS ultimo_utc
FROM public.order_confirmations
WHERE account_id = :'account_id'::uuid
GROUP BY 1
ORDER BY 1;

SELECT (confirmed_at AT TIME ZONE 'America/Lima')::date AS fecha_confirmacion_lima, count(*) AS cantidad
FROM public.order_confirmations
WHERE account_id = :'account_id'::uuid
  AND confirmed_at >= TIMESTAMPTZ '2026-11-27 05:00:00+00'
GROUP BY 1
ORDER BY 1;

ROLLBACK;
```

No inventar un UUID. Si hay dudas sobre cuál es la cuenta, o el propietario no la ha confirmado, **BLOCKED**. No mostrar datos personales ni volcar órdenes enteras. Informar conteos y zona horaria.

## GATE 2 — Compatibilidad exacta con producción

- Obtener imagen Docker activa, estado healthy, ID de imagen, commit real desplegado y `git status` de la copia fuente.
- Comparar la ruta `GET /api/orders/confirmed` activa con la del PR #186; **no asumir que producción está en `2242fc4d`**.
- Comprobar migraciones ya aplicadas, permisos y dependencias de `order_integration_settings`; no aplicar todo el backlog de migraciones por hacer un cambio visual.
- Respaldos verificables y ruta de rollback.
- PR #186 debe estar en CI verde y apto para la base productiva actual; no fusionarlo directamente con `main` desfasado.

## GATE 3 — Pruebas antes de activar

- Cuenta afectada: solo el UUID confirmado de WACRM; otras cuentas conservan `confirmed_orders_visible_from = NULL`.
- API: filtros de estado, búsqueda, filtro financiero, cursor y `limit+1` funcionando como antes.
- Los pedidos previos al corte no aparecen en la sección ni al buscar; 29/11 y fechas futuras aparecen; sin rutinas periódicas de limpieza.
- Recuento de `order_confirmations` **no cambia** antes/después. Tampoco hay `DELETE`/`UPDATE` de `order_confirmations`, vínculos ni Inkaclick.
- Si el dato configurado, la migración o el cliente de BD no coincide, abortar y revertir **solo la configuración de visualización**.

## Rollback del filtro (NO ejecutar sin aprobación expresa)

Devuelve la lista completa desde la siguiente petición, sin reiniciar la aplicación. Solo cambia `confirmed_orders_visible_from`. **No eliminar la columna**: el código nuevo la selecciona en el resolutor compartido, y sin ella fallan lista, logística, pagos y Shalom.

Guardar como archivo y ejecutar con `psql -X -v ON_ERROR_STOP=1 -v account_id=<UUID> -f <archivo>`. Aborta sin cambios si falta la variable o la columna, si la cuenta no tiene configuración, si el valor actual no es exactamente el esperado, si no hay exactamente una cuenta con corte o si la actualización no afecta exactamente una fila.

```sql
\set ON_ERROR_STOP on
BEGIN;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '10s';
SELECT set_config('wacrm.account_id', :'account_id', true);

DO $rollback$
DECLARE
  v_account  uuid := current_setting('wacrm.account_id')::uuid;
  v_expected constant timestamptz := TIMESTAMPTZ '2026-11-29 05:00:00+00';
  v_current  timestamptz;
  v_rows     integer;
BEGIN
  SELECT confirmed_orders_visible_from INTO v_current
  FROM public.order_integration_settings
  WHERE account_id = v_account
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'ABORT: la cuenta no tiene fila de configuracion';
  END IF;
  IF v_current IS DISTINCT FROM v_expected THEN
    RAISE EXCEPTION 'ABORT: valor actual inesperado: %', v_current;
  END IF;

  SELECT count(*) INTO v_rows
  FROM public.order_integration_settings
  WHERE confirmed_orders_visible_from IS NOT NULL;
  IF v_rows <> 1 THEN
    RAISE EXCEPTION 'ABORT: se esperaba 1 cuenta con corte, hay %', v_rows;
  END IF;

  UPDATE public.order_integration_settings
  SET confirmed_orders_visible_from = NULL
  WHERE account_id = v_account
    AND confirmed_orders_visible_from = v_expected;
  GET DIAGNOSTICS v_rows = ROW_COUNT;
  IF v_rows <> 1 THEN
    RAISE EXCEPTION 'ABORT: se esperaba 1 fila afectada, fueron %', v_rows;
  END IF;
END
$rollback$;

COMMIT;
```

Después, comprobar en solo lectura que no queda ninguna cuenta con corte.

**STOP:** estas verificaciones son de solo lectura. No ejecutar migración productiva, desplegar, fusionar o establecer la fecha de corte sin revisión explícita de evidencia y aprobación del usuario.
