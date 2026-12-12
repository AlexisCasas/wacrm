# Boletas con envío incierto: diseño de la resolución supervisada (DISEÑO, sin código)

## Estado actual (verificado en el código)
- Rutas existentes, todas apagadas por `WACRM_MANUAL_CARRIER_WRITE_ENABLED` **y** `WACRM_MANUAL_CARRIER_RECEIPT_RESOLUTION_ENABLED`: `…/manual-carrier-documents/[documentId]/resolve` (resolución humana: `confirmed_sent` con `wamid`, o `confirmed_not_sent`; motivo obligatorio ≤ 500; no envía nada), `…/flag-interrupted` (un `sending` obsoleto pasa a `uncertain`, solo revisión), `…/cancel-abandoned` (cancela una reserva obsoleta que nunca llegó a `sending`).
- Las tres usan `authorize()` (logística **o** supervisor), vinculan el despacho a documento + orden + cuenta con una lectura bajo RLS y delegan en RPC `SECURITY DEFINER` (`resolve_manual_carrier_receipt_send`, migración 20261222000010).
- **Ningún componente de interfaz las usa.** Hoy un envío `uncertain` solo se resuelve por API/SQL.

## Propuesta mínima (si el dueño la aprueba)
1. Pantalla en el panel de boletas del pedido (visible solo con un despacho `uncertain`/`sending` obsoleto/reserva obsoleta): estado del despacho, fechas, `wamid` si existe, evidencia disponible (huella del archivo, intentos) y el historial.
2. Acciones solo para **Supervisor**: «Confirmar que se envió» (pide `wamid` y motivo), «Confirmar que no se envió» (motivo) y, para los otros dos casos, «Marcar como incierto» / «Cancelar reserva abandonada». Motivo obligatorio, confirmación explícita, auditoría en el RPC existente.
3. Cambio de servidor: restringir las tres rutas a `operational_role = 'supervisor'` (hoy admiten logística) y comprobarlo también dentro del RPC si no lo hace; sin migración si el RPC ya registra actor y rol.
4. Garantías: nunca reenvío automático; nunca se asume fallo ante la duda; idempotente (el RPC ya devuelve el mismo resultado si el despacho ya fue resuelto); sin mensajes duplicados.
5. Pruebas: reutilizar el arnés (F5/F8 ya cubren `uncertain`): supervisor sí, logística y comercial no, otra cuenta 404, motivo vacío 400, doble clic = un solo resultado, flags apagados 403.

## Recomendación de fase
Esto **amplía el alcance** (UI nueva + endurecer permisos de 3 rutas). Se propone como **Fase 2**, no en este PR. Mientras tanto, y sin activar `RECEIPT_SEND`/`SEND`: activar `WACRM_MANUAL_CARRIER_RECEIPT_SEND_ENABLED` expone el envío de boletas; un envío incierto queda bloqueado (no se reenvía solo) y se resuelve por el procedimiento API con la bandera `RECEIPT_RESOLUTION` encendida solo durante la intervención, por un supervisor, con `psql`/`curl` autenticado y motivo; decisión del dueño.
