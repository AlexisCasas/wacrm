# WACRM-SHALOM-H3 — QA funcional, inventario y reconciliación controlada

Estado inicial: PARTIAL. H1 #225 2bb618ec (5/5 CI); H2 #226 4e0b97f3 (6/6 CI, 6007 PASS/557 skipped, H2 16/16, H1 SQL 85/85). H1/H2 permanecen en borrador. H2 migration 20261220000001 SHA256 972a677fd1b65f7f0ecc91519fded697e0ce6d3f6f946f5fa69d14033ee903c9. Sin merge ni despliegue.

## H3-A — Auditoría actual de solo lectura (VPS / Claude Code)

El inventario anterior reportó 73 vouchers validados con guía, 66 en packing y un envío. No son cifras actuales. Ejecutar únicamente tras confirmar la cuenta correcta y esquema real:
`DATABASE_URL` ya configurada de manera privada; `bash scripts/ops/shalom-h3/inventory.sh <UUID de cuenta>`. Usar una copia Git independiente al HEAD H3, nunca checkout del release productivo. SQL usa snapshot REPEATABLE READ READ ONLY, 45s statement timeout, 2s lock timeout y devuelve agregados. No imprime identificadores de guías, documentos, personas ni cuenta. Es clasificación preliminar compatible con el esquema previo a H1; más conservadora que el clasificador H1 para guías existentes duplicadas o suspendidas. No usar para decidir escrituras. Fallos de esquema deben documentarse, no instalar funciones para arreglarlos en producción.

Auditar también release/SHA y ledger, health, cron y configuración efectiva (solo valores permitidos), latencias y errores, rutas de polling/manual y notificaciones de ambos sistemas. No invocar el endpoint cron o refresh (escriben y consultan proveedor). No leer secretos completos, ni volcar entorno/cron con tokens. Evidencia bajo directorio 0700, archivos 0600. Revisar el respaldo world-readable señalado en H0 sin cambiar permisos todavía.

## H3-B — Propiedad y capacidad (decisión operativa)

Una reserva H2 es global solo dentro de la BD de WACRM, no coordina Inkaclick Cloud. Confirmar quién es dueño de polling por guía y de cada aviso (voucher, llegada, 15 días), ventanas, duplicados y consumidores adicionales. Comparar conjuntos de guías activas de ambos sistemas con un HMAC temporal común generado localmente por el operador, sin exportar datos crudos, claves ni hashes individuales; informar cardinalidades/intersección y evidencia de ventanas. Si no se puede comparar, marcar ownership UNKNOWN/BLOCKED. No apagar sistemas hasta aprobación del corte y confirmación de continuidad. No asumir que el límite contratado es la capacidad real.

Con el cron de 15 min y fase de proveedor de 110s, el límite H2 es min(50,batchSize,floor(min(110000,(leaseSeconds-15)*1000)/(timeoutMs+5000))). Ejemplos teóricos con lease 600s, sin pausas ni refrescos manuales: 30s, lote 3 => 12/h; 20s, lote 4 => 16/h; 15s, lote 5 => 20/h. 120s => 0: bloqueo deliberado. No reducir timeout sin evidencia de latencia real. Si necesita 120s, diseñar y probar ampliación coordinada de timeout HTTP/wrapper, lease, fase de proveedor, cron y margen para escrituras, no solo una variable. La latencia de fallos no sustituye la de respuestas exitosas. Capacidad cron no es cuota global: manuales y otros consumidores cuentan. Propuesta inicial conservadora 15 min, lote hasta 3, 30s únicamente si la latencia lo permite; no autorizada en producción. Dimensionar backlog actual, reintentos y consultas periódicas (origen/tránsito 180 min, destino 720 min), no solo la primera vuelta.

## H3-C — Reconciliación exacta y QA en copia restaurada

H1/H2 deben estar presentes en un clon desechable, no en producción. Reproducir backup/restore en entorno sin salida a Shalom/Meta y con flags reales de envío deshabilitados, proveedor simulado, secretos ficticios. Mantener la cuenta autorizada y fecha de corte. Ejecutar `reconcile.sh` sin --apply con supervisor autorizado. El script existente pagina en transacciones read-only separadas: para evidencia consistente usar clon congelado. Contrastar contra inventario, explicar diferencias de linked voucher/duplicate/suspension/cutoff. Totales completos, cero error, revisión individual de conflictos por personal autorizado sin enviar identificadores al chat. No corregir guías manuales ni reactivar terminales.

Pruebas: validar voucher y alta sin acción adicional; packing; primer poll; 503/429 y reinicio; recuperación 1/3/5/10 limitada; 404 aislado; 401/403; 5xx; error de aplicación/circuito; bandera apagada; suspendido/cancelado/entregado; refresh simultáneo; una notificación por episodio, no duplicados por segundo sistema, pagos y cierre sin cambios. Cubrir los escenarios adversos pendientes del documento H2, incluyendo fallos de persistencia sobre BD real, health y timeout; el CI verde no prueba todos. Repetir dry-run y comprobar ausencia de escrituras, luego aplicar SOLO en copia aislada (5 registros como primer lote), comparar estado/logs y repetir para idempotencia. El H1 RPC aplica por UUID/paginación, no por una allowlist aprobada; el primer lote no equivale a los primeros cinco elegibles y puede auditar omisiones/corregir identificadores automáticos. Antes de H4, diseñar gate de selección explícita/allowlist o demostrar procedimiento que garantice que solo se tocan casos aprobados. No usar --apply real.

## H3-D — Criterios para autorizar H4

1. Inventario actual de producción PASS; esquema y release constatados.
2. Ownership de polling y avisos confirmado, sin duplicidad y con corte acordado.
3. Parámetros efectivos compatibles con H2 y latencia medida; capacidad suficiente. Si no, correctivo probado.
4. Reconciliación exacta, diferencias explicadas, conflictos y errores bloqueados, sin históricos fuera de política.
5. QA sintético/restaurado de escenarios pendientes con evidencia; plan de rollback ensayado; backup con acceso restringido.
6. Decisión comercial explícita: mantener finalización pagado+entregado aunque packing no cerrado o cambiar mediante PR posterior. No se modifica aquí.
7. Plan H4 separado, autorización explícita para despliegue, flags y aplicación histórica. Corte de polling y mensajes coordinado; apagar auto-register no detiene envíos existentes.

Rollback H4 (propuesta): apagar consultas y envíos globales antes de cambiar aplicación, impedir nuevos registros automáticos, pausar los auto-registrados con H1 PAUSE si se autoriza, no eliminar historia ni reiniciar circuito indiscriminadamente. Verificar que no hay procesos en vuelo y que el otro sistema puede recuperar el ownership sin duplicados. No ejecutar en H3.

## Evidencia

CI H3 comprueba el inventario preliminar y H1 dry-run sobre cuatro vouchers sintéticos; no se ha ejecutado en producción. Reportar H3-A a D con PASS/PARTIAL/BLOCKED, referencia de archivos, cantidades sin PII, diferencias y decisión siguiente. No se han realizado consultas externas, migraciones nuevas ni envíos.
