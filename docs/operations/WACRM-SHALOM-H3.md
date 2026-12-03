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

## Actualización H3-A / H3-B — 2026-12-03

### Evidencia GitHub

H3 commit 634048b2: CI 47142959326 PASS (6007 pruebas aprobadas, 557 omitidas; lint, typecheck, build); readiness QA 47142959347 PASS (replay completo, H3_INVENTORY_QA=PASS: cuatro vouchers sintéticos, uno elegible, uno incompleto, dos en conflicto; coincide el dry-run H1; sin escrituras de envíos, consultas ni mensajes). PR #227 draft. H1/H2 permanecen intactos.

### Informe VPS entregado por Claude Code (solo lectura)

H3-A PARTIAL: release 21969e08 sano, H1/H2 no instalados, ledger no constatado; inferencia por objetos de BD. 89 vouchers validados, 88 sin envío, 82 packing, un envío existente, 83 candidatos preliminares, cuatro excluidos de lista, uno anulado, uno contradictorio. Cero guías incompletas o inválidas; una repetida con pedido anulado. Cuatro anteriores al corte, tres candidatos; propuesta no aprobada: reservar esos tres (hasta 80 antes del cruce de ownership). No hay respuesta exitosa de WACRM; tres consultas 404 en siete días. Timeout efectivo 120s incompatible con H2. Avisos activos, 78 candidatos con pago parcial, plantilla de llegada con saldo faltante. Carga 8–12 en cuatro CPU, causa no determinada. Último volcado completo hallado 30/11 (369 MB), índice legible, checksum y restauración no probados; copia de archivos parcial. Diez volcados antiguos legibles localmente, dos WACRM y otros Denplant. El del 24/11 está en directorio accesible solo por root (rectificación del H0). No se cambiaron permisos, datos ni servicios.

### Evidencia independiente Inkaclick Cloud

Consulta SELECT agregada vía conector Supabase a las 16:04:38 UTC (11:04:38 Lima). Cron activo cada cinco minutos; circuit normal, failures 0, pause_level 0, recovery_stage 0, retry queue 31 (30 vencidos), último éxito 16:00:13 UTC. 231 filas de vouchers con éxito persistido en últimas 24h; 124 filas con whatsapp_destino_sent_at en últimas 24h. No equivalen a número de consultas ni a confirmaciones de entrega de WhatsApp. Edge Functions activas sync-shalom-statuses v23 y notify-destination-vouchers v20. Fuente GitHub Inkaclick c0faf082: sincronizador llama al notificador ante transición a en_destino; política Inkaclick deja de consultar en destino, entregado y no_encontrado (no es la misma política de WACRM).

Para confirmed_orders no test con source=wacrm y external_order_id no nulo: 1787 pedidos (1741 creados en 30 días), 1646 pedidos con voucher vinculado, 1848 filas de vouchers con formato de guía válido, 594 filas de vouchers consultadas en últimos siete días y 369 filas con aviso de destino registrado en últimos siete días. Son conteos agregados de toda la población vinculada, NO una intersección de las 83 candidatas. No se accedió a credenciales ni se modificó Cloud. H3-B PARTIAL: actividad y vínculo de origen demostrados, coincidencia exacta de guías, cuota compartida y ownership futuro pendientes.

### Próximas verificaciones y decisiones

- Cruzar las 83 candidatas con confirmed_orders.external_order_id (source=wacrm), y luego guía normalizada; distinguir coincidencia exacta, otro identificador, sin asociación, duplicados, ya avisados, y terminales. Usar HMAC temporal común en sesión privada si ambos accesos disponibles, solo agregados. Alternativa: lista de UUID técnicos de pedido en archivo privado para comparar external_order_id vía conector, sin nombres, teléfonos, DNI ni guías; identidad de pedido sola no prueba identidad de guía. No transferir secretos ni publicar listados en GitHub. Sin cruce completo no autorizar activación.
- Recomendación: Inkaclick conserva seguimiento y avisos actuales hasta corte explícito; WACRM asume únicamente las guías acordadas tras piloto y deduplicación histórica. No detener Inkaclick globalmente. Separar guías y avisos por ownership. No se ha autorizado cambio.
- 83 * 8 = 664 consultas/día si todas siguen en origen/tránsito y se respeta intervalo 180 min. 15 min/lote 3 = 288/día; 15 min/lote 5 = 480/día. Ejemplo teórico 5 min/lote 3/timeout 30s = 864/día, margen 200 antes de fallos y refrescos, condicionado a latencias y capacidad total compartida. 120s sigue incompatible. No ajustar a 30s sin evidencia. Evaluar latencia útil histórica Inkaclick (si existe) y cron/lease; carga de VPS exige prudencia.
- Mantener corte de mensajes WACRM durante activación inicial si se autoriza; falta plantilla de llegada con saldo, revisar 78 pagos parciales y avisos ya enviados; no enviar plantilla de saldo cero a clientes con deuda ni reenviar avisos históricos. Decisión comercial finalización packing sigue pendiente.
- H4 queda bloqueado por ownership exacto, configuración/capacidad, mensajería y selección explícita de reconciliación; H3-C/D aún pendientes.

### Decisión de respaldo del usuario

El usuario indicó expresamente omitir un backup/respaldo al momento de ejecutar el despliegue. Se elimina la generación de un volcado nuevo del procedimiento H4; conservar los existentes, sin borrar ni sobrescribir. Esto sustituye el requisito de generar respaldo previo nuevo, no certifica que los existentes sean restaurables ni autoriza un despliegue ahora. Riesgo aceptado de no contar con un punto de recuperación recién creado: el último volcado localizado no tiene checksum/restauración verificados, y un rollback de app no recupera datos. Si se usa una copia ya existente para QA, hacerlo en aislamiento, sin generar un nuevo respaldo ni restaurar producción. Dejar constancia de la limitación en el cierre H4. Corrección de permisos de volcados queda como tarea independiente, pendiente de autorización.

Estado: WACRM_SHALOM_H3 = PARTIAL. Sin despliegue, merge, migraciones, cambios de flags ni consultas reales a Shalom/Meta.
