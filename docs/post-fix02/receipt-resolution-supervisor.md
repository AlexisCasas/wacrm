# OLVA-RESOLUTION-01 (Mejora 2): resolución supervisada de envíos inciertos de boletas

Alcance: solo resolver (registrar) envíos de boletas `uncertain`, `sending` huérfano o `claimed` abandonado. Nada reenvía mensajes.

- Solo Supervisor de la misma cuenta (RPC `order_logistics_require_supervisor`); Logística, Comercial, owner sin rol y otras cuentas reciben 42501/403.
- Motivo obligatorio (10–500 caracteres, sin caracteres de control) y atestación `confirmed_checked` en la ruta `resolve`.
- «Enviado» solo con evidencia: mensaje saliente persistido con ese wamid en la conversación del pedido (`verified`) o Meta aceptó pero no se guardó (`persist_failed`) con wamid válido (`provider_reported`).
- «No enviado» se rechaza si hay mensaje candidato vivo, si Meta aceptó, o antes de 10 min del intento; resultado `no_trace` o `provider_failed`.
- Idempotente y serializado (lock del pedido + fila); mismo resultado dos veces = `changed:false`; wamid único; la respuesta tardía de Meta no revive un envío resuelto.
- Un envío `sent` correcto nunca se toca. Un nuevo envío tras «no enviado» es solo manual (nueva clave).
- Lectura: `GET .../manual-carrier-documents/{id}/resolution-review` (solo Supervisor).
- Flags de servidor (apagados): `WACRM_MANUAL_CARRIER_WRITE_ENABLED` + `WACRM_MANUAL_CARRIER_RECEIPT_RESOLUTION_ENABLED`. Sin flag público nuevo: la UI se oculta si la API responde 403/404.
- Migración aditiva `20261228000000` (columna `evidence` + funciones). Riesgo residual: un «no enviado» con `no_trace` no puede excluir una entrega muy tardía de Meta posterior a 10 min.
