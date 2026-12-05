# OLVA-FIX-02: activación controlada de las correcciones (PROCEDIMIENTO, NO EJECUTADO)

Estado de esta imagen: la UI de correcciones está **compilada** (dos flags públicas `NEXT_PUBLIC_…=true`), pero las dos flags de **servidor** quedan **sin definir** (apagadas). Con ellas apagadas la UI se ve, pero cada acción responde 403 explicado y no cambia nada. Nada de este documento se ejecuta sin autorización nueva y expresa.

## 0. Prerrequisitos (en este orden, cada uno con autorización expresa)
1. Backup fresco y verificado de la base.
2. Migraciones `20261224000000` y `20261224000001` aplicadas (límites de producción: `lock_timeout=3s`, `statement_timeout=60s`; aditivas, reejecutables). La imagen anterior (`olva-errmsg-24c7f0e2`) sigue funcionando sobre el esquema migrado (job `compat`).
3. Cutover blue/green a la imagen candidata `wacrm-app:olva-fix02-<sha8>` **sin tocar `.env.local`**. Verificar que sigue igual: PACKAGING activo, `RECEIPT_SEND` y `SEND` sin definir.
4. Verificación no destructiva tras el cutover (ver §3) con las flags de servidor todavía sin definir.

## 1. Líneas exactas para `/opt/apps/wacrm/.env.local` (solo servidor, runtime; NO requieren reconstruir la imagen)
Activar **primero REINICIAR** (corrige un embalaje iniciado por error, solo antes de enviar la plantilla) y observar; después **RETIRAR**:

```
# Paso 1
WACRM_MANUAL_CARRIER_PACKAGING_RESTART_ENABLED=true
# Paso 2 (solo después de observar el paso 1)
WACRM_MANUAL_CARRIER_RECEIPT_WITHDRAW_ENABLED=true
```

No se tocan `WACRM_MANUAL_CARRIER_SEND_ENABLED` ni `WACRM_MANUAL_CARRIER_RECEIPT_SEND_ENABLED`. Las flags públicas ya están compiladas en la imagen: no se añade nada `NEXT_PUBLIC_…`.

## 2. Recreación blue/green con la MISMA imagen
Las flags de servidor se leen en tiempo de ejecución, así que basta recrear el contenedor con la misma imagen y el `.env.local` actualizado (mismo procedimiento blue/green del kit de despliegue: levantar el contenedor nuevo, comprobar `/login` y el health del alias, mover el alias, conservar el contenedor anterior parado para rollback). No se hace `docker build` ni se carga otra imagen.

## 3. Verificación posterior NO destructiva (sin enviar mensajes, sin cambiar datos reales)
- Con las flags de servidor sin definir: abrir un pedido manual de prueba/real **solo para leer**; el menú «Acciones de la boleta» y el botón «Reiniciar embalaje» se ven; `GET …/manual-corrections` responde 200 y el historial se lee.
- Tras el paso 1: `POST …/manual-packaging/restart` NO se prueba sobre pedidos reales. Comprobar únicamente que el contenedor arrancó con la variable (`docker exec <ctr> printenv | grep WACRM_MANUAL_CARRIER_PACKAGING_RESTART`), que no hay errores en `docker logs`, y que Shalom, pagos, vouchers, búsqueda por DNI, Inbox y Flows siguen respondiendo igual.
- Cualquier ejercicio real de una corrección lo decide y ejecuta el responsable sobre un pedido concreto y acordado: queda en el historial inmutable y no se puede deshacer salvo con una nueva acción.
- Vigilar 24 h: errores 5xx de las rutas `…/withdraw` y `…/restart`, y que no aparezcan mensajes duplicados en WhatsApp (estas rutas nunca envían ni reenvían mensajes).

## 4. Desactivación (inmediata, sin perder datos)
1. Quitar de `.env.local` la(s) línea(s) `WACRM_MANUAL_CARRIER_PACKAGING_RESTART_ENABLED` / `WACRM_MANUAL_CARRIER_RECEIPT_WITHDRAW_ENABLED`.
2. Recrear el contenedor con la misma imagen. Las acciones vuelven a responder 403 explicado; el historial de correcciones ya registrado sigue visible (solo lectura).
3. Rollback completo de la imagen (si hiciera falta): volver al contenedor anterior parado (`olva-errmsg-24c7f0e2`). El esquema migrado es compatible. El SQL de recuperación `olva-fix02-rollback.sql` solo se usa si no existe ningún embalaje en estado `restarted` (si existe, se niega a ejecutarse y se explica cómo cerrar el ciclo antes).
