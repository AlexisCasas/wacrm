# Otras agencias: claim de plantilla de embalaje — QA local obligatorio

**Estado:** solo GitHub. Migración NO aplicada; pruebas NO ejecutadas; NO existe envío real.

## Alcance del incremento
El nuevo ledger `order_manual_packaging_dispatches` está separado del ledger de Shalom. La RPC `claim_manual_packaging_dispatch` valida usuario, pedido, modalidad manual explícita y embalaje iniciado. La misma `request_key` representa el mismo envío; un envío abierto bloquea otro y uno ya enviado bloquea envíos nuevos. Por ahora solo reserva operaciones; no cambia estados ni llama a WhatsApp.

## Bloqueos conocidos
- Falta `mark sending`, `finish sent/failed/uncertain` y resolución manual de envíos inciertos.
- Falta conectar plantilla existente, variantes por saldo y servicios de WhatsApp con el ledger.
- Falta pasar a Procesado exclusivamente cuando el envío se confirma.
- Falta validar el SQL con PostgreSQL real y ejecutar pruebas locales.
- No habilitar API de escritura ni selector antes de cerrar toda esta cadena.

## Casos mínimos de QA local
1. Sin configuración de seguimiento -> Shalom por defecto, claim manual denegado.
2. Modalidad Shalom explícita -> denegado.
3. Manual sin boleta ni inicio de embalaje -> denegado.
4. Manual y embalaje iniciado -> un solo claim válido.
5. Repetir request_key mientras está abierta -> no genera segundo claim.
6. Segunda request_key concurrente -> bloqueada.
7. Mismo request_key con otra plantilla -> conflicto.
8. Envío ya confirmado en un incremento posterior -> nuevos claims denegados.
9. Usuario sin rol logístico o de otra cuenta -> denegado.
10. Todas las rutas actuales de Shalom sin modificación ni regresión.
11. Inexistencia de llamadas reales a WhatsApp/Shalom durante pruebas.
12. Probar migración, roles, RLS, bloqueo y concurrencia en PostgreSQL local aislado; medir deadlocks, fallos y rollback.

**Regla de GO:** no declarar PASS sin pruebas ejecutadas ni usar datos/clientes reales. Cualquier integración posterior deberá revalidar la rama base y el manifiesto de migraciones.
