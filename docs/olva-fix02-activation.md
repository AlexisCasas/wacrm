# OLVA-FIX-02: activación de las correcciones DENTRO del cutover (PROCEDIMIENTO, NO EJECUTADO)

Decisión del usuario: un único despliegue con las tres correcciones operativas, sin botones visibles pero deshabilitados. La imagen lleva compiladas las dos flags públicas de UI; las dos flags de **servidor** se encienden en el MISMO cutover blue/green (no van en la imagen). Si por error quedaran sin definir, cada acción respondería 403 explicado sin cambiar nada. `RECEIPT_SEND` y `SEND` siguen sin definir. Nada de este documento se ejecuta sin el GO expreso del usuario.

## 0. Prerrequisitos (en este orden, cada uno con autorización expresa)
1. Backup fresco y verificado de la base.
2. Migraciones `20261224000000` y `20261224000001` aplicadas (límites de producción: `lock_timeout=3s`, `statement_timeout=60s`; aditivas, reejecutables). La imagen anterior (`olva-errmsg-24c7f0e2`) sigue funcionando sobre el esquema migrado (job `compat`).
3. Cutover blue/green a la imagen `wacrm-app:olva-fix02-<sha8>` con las dos líneas de §1 añadidas a `.env.local` (única edición). Verificar que sigue igual: PACKAGING activo, `RECEIPT_SEND` y `SEND` sin definir.
4. Verificación no destructiva tras el cutover (§3).

## 1. Líneas exactas para `/opt/apps/wacrm/.env.local` (solo servidor, runtime), añadidas junto a la existente `WACRM_MANUAL_CARRIER_WRITE_ENABLED`

```
WACRM_MANUAL_CARRIER_RECEIPT_WITHDRAW_ENABLED=true
WACRM_MANUAL_CARRIER_PACKAGING_RESTART_ENABLED=true
```

No se tocan `WACRM_MANUAL_CARRIER_SEND_ENABLED` ni `WACRM_MANUAL_CARRIER_RECEIPT_SEND_ENABLED`. Las flags públicas ya están compiladas en la imagen: no se añade nada `NEXT_PUBLIC_…`.

## 2. Recreación blue/green con la MISMA imagen
Las flags de servidor se leen en tiempo de ejecución: el contenedor nuevo arranca con la imagen y el `.env.local` ya actualizado (mismo procedimiento blue/green del kit de despliegue: levantar el contenedor nuevo, comprobar `/login` y el health del alias, mover el alias, conservar el contenedor anterior parado para rollback). No se hace `docker build` ni se carga otra imagen.

## 3. Verificación posterior NO destructiva (sin enviar mensajes, sin cambiar datos reales)
- Con las flags ya encendidas: abrir un pedido manual de prueba/real **solo para leer**; el menú «Acciones de la boleta» y el botón «Reiniciar embalaje» se ven; `GET …/manual-corrections` responde 200 y el historial se lee.
- Comprobar que el contenedor tiene las dos variables y NO tiene `RECEIPT_SEND`/`SEND` (`docker exec <ctr> printenv | grep WACRM_MANUAL_CARRIER`).
- `POST …/withdraw` y `…/restart` NO se prueban sobre pedidos reales salvo acuerdo expreso. Comprobar que no hay errores en `docker logs`, y que Shalom, pagos, vouchers, búsqueda por DNI, Inbox y Flows siguen respondiendo igual.
- Cualquier ejercicio real de una corrección lo decide y ejecuta el responsable sobre un pedido concreto y acordado: queda en el historial inmutable y no se puede deshacer salvo con una nueva acción.
- Vigilar 24 h: errores 5xx de las rutas `…/withdraw` y `…/restart`, y que no aparezcan mensajes duplicados en WhatsApp (estas rutas nunca envían ni reenvían mensajes).

## 4. Desactivación (inmediata, sin perder datos)
1. Quitar de `.env.local` las dos líneas de §1.
2. Recrear el contenedor con la misma imagen. Las acciones vuelven a responder 403 explicado (la UI sigue visible: es la imagen); el historial de correcciones ya registrado sigue visible (solo lectura).
3. Rollback completo de la imagen (si hiciera falta): volver al contenedor anterior parado (`olva-errmsg-24c7f0e2`). El esquema migrado es compatible. El SQL de recuperación `olva-fix02-rollback.sql` solo se usa si no existe ningún embalaje en estado `restarted` (si existe, se niega a ejecutarse y se explica cómo cerrar el ciclo antes).
