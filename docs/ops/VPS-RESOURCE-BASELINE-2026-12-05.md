# VPS: auditoría de recursos y backlog (2026-12-05)

**Estado:** documentación de evidencia; no autoriza cambios productivos. **Equipo:** VPS srv1917080, 4 vCPU, 15 GiB RAM; WACRM, Supabase, Dentalpin y Spa comparten recursos. Datos tomados de las auditorías de Claude Code comunicadas el 5-dic-2026; son muestras, no una medición continua. Las métricas deben refrescarse antes de intervenir.

## Línea base y cambios efectuados

- Disco: aproximadamente 193 GB utilizables, inicialmente 161 GB usados/32 GB libres; una medición posterior indicó 167.7 GB usados/39.2 GB libres (distintas unidades/redondeos y momentos). No mezclar cifras sin igualar unidades.
- /opt/backups: ~59 GB, de los cuales /opt/backups/wacrm ~57 GB. /opt/apps ~36 GB; /var/lib/docker ~10 GB; /home ~8.9 GB.
- Worktrees QA pr126 y pr121 retirados; posteriormente se retiraron `wacrm-ads-test-clock`, `wacrm-release-meta-bulk`, `wacrm-replace-waiting`. Recuperación real de la segunda tanda ~2.2 GB. `wacrm-main-1da39f60` permanece pendiente.
- Quedan protegidos respaldos de Storage, PostgreSQL, volúmenes, datos reales, rollback reciente, QA activo y trabajo Git no publicado. Nunca usar `docker system prune -a --volumes` ni `git worktree prune` indiscriminadamente.
- RAM: ~9.7–9.9 GiB disponibles, PSI memoria 0; no hay presión de memoria confirmada. ~15 sesiones de Claude Code consumían ~2.75 GiB RSS, con CPU bajo. No matar sesiones sin identificar propietario/uso.
- 25 contenedores activos sin unhealthy en los controles observados. No inferir salud perpetua.
- CPU: 4 vCPU, load de ~6 y picos 7–9.9; PSI CPU some ~32–45%; CPU steal 5–18%, con una muestra hasta 33%. CPU idle entre ráfagas; I/O PSI bajo. CPU steal amerita ticket a Hostinger con series temporales.

## Backlog centralizado, ordenado por impacto probable

| ID | Prioridad | Evidencia | Trabajo siguiente | Criterio de éxito | Restricción |
| --- | --- | --- | --- | --- | --- |
| CPU-01 | P0 | `supabase-db` hasta 207% durante ráfagas; `conversations` 0.9–4.6 s de media en variantes observadas; RPC de conversation_ids ~640 ms | Perfilado de planes y métricas de Inbox en QA aislado; identificar paginación, filtros e índices antes de proponer cambios | Latencia p50/p95 y CPU por solicitud menores con mismas filas/visibilidad | No correr EXPLAIN ANALYZE en producción; no cambiar API ni Shalom |
| CPU-02 | P0 | `profiles`: ~31 M seq scans/70 min, tabla de 18 filas; política invoca `conversation_operational_access` por fila | Perfilar en QA el costo de RLS y alternativas que preserven autorización | Reducción de ejecuciones y resultados idénticos por rol, tenant, pedidos y mensajes | Seguridad: QA de Comercial, Logística y Supervisor antes de migrar |
| CPU-03 | P1 | `supabase-auth` hasta 51% en ráfaga; ~7.5 req/s `/user`; middleware y rutas podrían duplicar consultas | Inventariar llamadas reales y validar estrategia de caché/claims en QA, incluida expiración/revocación | Menos requests con autenticación y permisos sin regresiones | Requiere código/despliegue; no reducir controles de autorización |
| CPU-04 | P1 | Steal hipervisor 5–18%, pico puntual 33% | Capturar serie acotada sin carga adicional y solicitar revisión del host a proveedor | Menor CPU steal sostenido / respuesta documentada | No migración o reinicio sin aprobación |
| CPU-05 | P2 | ~13 crons alineados; tras desfase de 5 monitores ~8 coincidentes | Vigilar PSI, load y duraciones p95 en franjas similares, sin alterar cron crítico | Menos picos y ninguna alerta/retraso adicional | Cambios ya aplicados: alerts :02/10, bsuid-collect :01/10, orders-health :03/5, sheets-health :04/5, bsuid-watch :01/5. No mover shalom, flows, orders ni webhook |
| DISK-01 | P2 | Backups WACRM ~57 GB; ops03-storage ~23.6 GB con más archivos que Storage vivo | Inventario de retención y restaurabilidad externa, con verificación de integridad y aprobación | Espacio liberado sin perder evidencia ni recuperabilidad | No borrar copias, tar parcial, datos de clientes o volúmenes sin autorización |
| RAM-01 | P3 | ~9.7 GiB available, PSI 0 | Solo revisar sesiones inactivas con su propietario | Memoria disponible estable, sin cerrar sesión útil | No limpiar page cache ni reiniciar contenedores |
| SHEETS-01 | Separado | reconcile atención desde 11-nov, pero ~7.5 s transcurridos cada 30 min, bajo peso CPU | Documentar contrato de fuente de verdad y diseñar reconciliación no destructiva | Reporte respeta edición de cliente; alertas reales siguen detectables | No confundir corrección Sheets con mejora CPU |

## Diagnóstico de causas y límites

- PostgreSQL + RLS y lecturas del Inbox concentran el potencial de ahorro. Los porcentajes de `pg_stat_statements` son tiempos acumulados de ejecución, **no** porcentaje de CPU; comprobar antes de atribuir.
- `supabase-auth` registra avisos repetidos de `X-Forwarded-Host`; suprimirlos puede requerir recrear el contenedor. No hacerlo en caliente sin ventana.
- Incrementar `shared_buffers` requiere reiniciar PostgreSQL, no está aprobado y podría no beneficiar con I/O wait bajo.
- Dispersar crons reduce simultaneidad, **no** necesariamente CPU promedio. Cambios de monitor ya realizados sin reinicio; hubo huecos transitorios de una sola vez durante el cambio.
- El proceso `reconcile` de Sheets no es causa material de CPU elevada; no deshabilitarlo para ahorrar CPU.

## Plan de intervención y puertas

1. Primero establecer línea base reproducible de intervalos equivalentes: load 1/5/15, PSI CPU, steal, CPU por contenedor, p50/p95 del Inbox, requests a `/user`, estado de contenedores, errores de cron y DB. Muestreo ligero sin credenciales, PII ni carga artificial.
2. Desarrollar mejoras CPU-01 y CPU-02 **solo en QA aislado** con datos sintéticos. Comparar planes/latencias y autorización RLS matriz multirol/multicuenta, sin alterar el flujo Shalom.
3. En paralelo estudiar CPU-03 de manera aislada, preservando revocación de sesiones, permisos y RLS. Evitar cambios simultáneos de DB y Auth.
4. Preparar PR separados, alcance explícito, QA E2E y rollback; solicitar autorización de despliegue en una ventana viable. Ninguna aprobación de este documento equivale a GO productivo.
5. Verificar después de cualquier despliegue latencia, tráfico, roles, carga de DB, 25 servicios conocidos y ausencia de errores. Si falla, detener y aplicar plan de reversión revisado.
6. DISK-01 requiere política de retención y copias externas verificadas. No considerar snapshots de panel como copias externas confirmadas sin comprobar alcance.

**Pendientes fuera de alcance:** `wacrm-main-1da39f60`, `wacrm-qa-pr124`, `call03b2`, `log00h`, caché npm utilizada por MCP. Ninguno autorizado a eliminar.
