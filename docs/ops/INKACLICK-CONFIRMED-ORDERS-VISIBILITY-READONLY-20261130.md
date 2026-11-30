# WACRM — auditoría previa a limpieza visual de «Pedidos confirmados»

**Alcance estricto:** únicamente la lista `/confirmed-orders` de WACRM para la cuenta de WACRM asociada a Inkaclick. **NO operar la plataforma externa Inkaclick. NO eliminar ni modificar pedidos, chats, mensajes, contactos, pagos, envíos, documentos o estados.**

## Comportamiento aprobado

- Ocultar en `GET /api/orders/confirmed` los registros con `confirmed_at < 2026-11-29T05:00:00Z` (antes del **29/11/2026 00:00** de Lima).
- Mantener visibles los registros confirmados a partir de ese instante, incluyendo 29/11, 30/11 y días futuros.
- El corte es fijo, por cuenta, no móvil. Los pedidos existentes permanecen en la base de datos.
- Ningún cambio de otros endpoints, cron, búsquedas en Inbox, logística ni plataforma Inkaclick.

## GATE 1 — Solo lectura: identificar cuenta y contabilizar

Ejecutar en **la base de WACRM que utiliza la aplicación productiva**, usando una sesión de base de datos con autorización explícita. No ejecutar en la base de Inkaclick. El bloque siguiente no escribe nada y deja la transacción en READ ONLY.

```sql
BEGIN TRANSACTION READ ONLY;

-- 1. Candidatos: el nombre es solo una pista, no prueba de identidad.
SELECT id, name
FROM public.accounts
WHERE lower(regexp_replace(name, '[[:space:]]+', '', 'g')) = 'inkaclick'
ORDER BY id;

-- 2. Tras validar externamente el UUID correcto, SUSTITUIR el marcador.
-- Si no está confirmado el UUID, NO ejecutar el siguiente bloque.
WITH target AS (
  SELECT id
  FROM public.accounts
  WHERE id = '<UUID_WACRM_VERIFICADO>'::uuid
    AND lower(regexp_replace(name, '[[:space:]]+', '', 'g')) = 'inkaclick'
),
buckets AS (
  SELECT
    o.id,
    o.confirmed_at,
    CASE
      WHEN o.confirmed_at < TIMESTAMPTZ '2026-11-29 05:00:00+00' THEN 'ocultar_de_lista'
      WHEN o.confirmed_at < TIMESTAMPTZ '2026-12-01 05:00:00+00' THEN 'mantener_29_30_nov'
      ELSE 'mantener_desde_01_dic'
    END AS decision
  FROM public.order_confirmations AS o
  INNER JOIN target AS t ON t.id = o.account_id
)
SELECT decision, count(*) AS cantidad, min(confirmed_at) AS primero_utc, max(confirmed_at) AS ultimo_utc
FROM buckets
GROUP BY decision
ORDER BY decision;

-- 3. Verificar el límite horario en Lima sin exponer datos de clientes.
WITH target AS (
  SELECT id FROM public.accounts
  WHERE id = '<UUID_WACRM_VERIFICADO>'::uuid
    AND lower(regexp_replace(name, '[[:space:]]+', '', 'g')) = 'inkaclick'
)
SELECT (o.confirmed_at AT TIME ZONE 'America/Lima')::date AS fecha_confirmacion_lima,
       count(*) AS cantidad
FROM public.order_confirmations o
JOIN target t ON t.id = o.account_id
WHERE o.confirmed_at >= TIMESTAMPTZ '2026-11-27 05:00:00+00'
GROUP BY 1
ORDER BY 1;

ROLLBACK;
```

El UUID es un marcador intencional; no inventar uno. Si hay cero o múltiples cuentas candidatas, o un nombre que no coincide, **BLOCKED** hasta determinar la cuenta correcta. No mostrar datos personales ni volcar órdenes enteras. Informar conteos y zona horaria.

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

**STOP:** estas verificaciones son de solo lectura. No ejecutar migración productiva, desplegar, fusionar o establecer la fecha de corte sin revisión explícita de evidencia y aprobación del usuario.
