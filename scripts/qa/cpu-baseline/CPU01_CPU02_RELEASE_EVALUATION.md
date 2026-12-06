# WACRM — Evaluación integral de CPU-01 + CPU-02 (pre-release QA)
Fecha: 2026-12-06. Estado: **NO-GO para despliegue productivo; pendiente de los gates del PR de JWT/reconexión**.

## Base y evidencia de GitHub
- CPU baseline (sintético), PR #285, con baseline de 56,300 contactos, 47,300 conversaciones, 201,500 mensajes y tres cuentas.
- CPU-01, PR #286, variante experimental `cpu01_qa.inbox_conversation_order_states`. No sustituye la RPC productiva.
- CPU-02, PRs #287–#290, optimización experimental de SELECT en `conversations` mediante account/mode por sentencia SQL, sin modificar los INSERT/UPDATE/DELETE productivos.
- PR #291, SHA `a0e44558803f075f87b4cd4c5f0d4928983f990d`: CI y E2E Auth/PostgREST/Realtime WebSocket PASS en GitHub Actions descartable.
- PR #292, SHA `db5f65b544af5e72c5a6163b753e5399d32a6bc2`: CI y E2E HTTP/PostgREST GET/PATCH/DELETE PASS.
- PR #293, SHA `c31810576f7067311acd127e67d39f7a5c63811c`: CI y E2E HTTP concurrente PASS. 216 solicitudes de la extensión por versión, baseline y candidato. No es benchmark de carga real.

## Métricas observadas en QA (sintético)

| Escenario | Antes | Después | Reducción de perfiles |
|---|---:|---:|---:|
| CPU-02: conteo Supervisor, scans `profiles` | 83,300 | 47,301 | 43.2% |
| CPU-02: listado 1,000 Supervisor | 3,162 | 2,163 | 31.6% |
| CPU-02: listado 1,000 Comercial | 3,126 | 2,085 | 33.3% |
| CPU-02: listado 1,000 Logística | 47,876 | 25,939 | 45.8% |
| CPU-02: lectura PK Supervisor | 2 | 2 | 0% |
| CPU-01: RPC Supervisor 1 ID scans profiles (otra comparación QA) | 4,037 | 2,018 | 50.0% |
| CPU-01: RPC Logística 1 ID scans profiles (otra comparación QA) | 4,037 | 2,018 | 50.0% |

Datos tomados del log de QA de PR #288, antes de los últimos ajustes. Los PR posteriores generan métricas antes/después en el MISMO runner. Esta tabla es una referencia histórica, **no** una medición actualizada de la VPS ni un cálculo de utilización de CPU. No sumar los porcentajes de CPU-01 y CPU-02. Los contadores de EXPLAIN son ejecuciones de exploración de tabla; no equivalen al número de consultas HTTP ni al consumo de CPU. Los tiempos en el runner son variables; reducción de scans no garantiza reducción de p50/p95.

## Contrato funcional y seguridad

PASS verificado en pruebas sintéticas previas: paridad de esquema, roles/flags, matriz de lectura y escritura, no lectura entre cuentas, routing dinámico, SQL concurrente de ocho conexiones, WebSockets Realtime para handoff y compartir conversaciones, HTTP GET/PATCH/DELETE, HTTP GET concurrente entre usuarios.

La nueva extensión requiere como gates:
1. Renovación de JWT desde GoTrue con identidad inalterada y acceso correcto tras renovar.
2. Desuscribir/reconectar WebSocket y comprobar recepción permitida/bloqueada de nuevos mensajes según etapa vigente.
3. Ejecutar lotes HTTP concurrentes **después de transiciones confirmadas**; comprobar que las respuestas no usen permisos obsoletos. Las solicitudes in-flight concurrentes con el COMMIT de transición no tienen instantánea común: evitar exigirles una visibilidad arbitraria.
4. Ejecutar todo contra la RLS original y candidata con los mismos resultados y comparar las salidas de HTTP; CI y Realtime deben quedar verdes sobre el SHA exacto.

## Pendientes reales antes de un GO
- **Revisar resultados de la nueva extensión** (CI + WebSocket + HTTP); no convertir un PR abierto en PASS.
- Valorar prueba de transición verdaderamente concurrente con escrituras si se define formalmente semántica de snapshots/consistencia.
- Auditoría de seguridad del SQL final del helper SECURITY DEFINER, grants, `search_path` y RLS completo, Realtime, multitenancy y regresiones de anonimato.
- Construir una **migración productiva revisada**: las SQL actuales de CPU-01/02 son explícitamente solo QA. Confirmar revert/rollback, lock impact, compatibilidad de PostgREST/Realtime con la versión real.
- Verificar versión/esquema/índices reales, carga de VPS y p50/p95/trazas de consultas con datos anonimizados y **solo lectura**; no deducir ahorro de CPU de los experimentos en GitHub.
- Preflight de carga/ventana y autorización **explícita del usuario** para cualquier migración o despliegue, sin alterar otros módulos, Shalom ni Caddy.

## Decisión

**NO-GO producción** hasta cumplir todas las puertas, revisar resultados y obtener autorización explícita. Sin merge de PRs Draft; sin tocar VPS o datos productivos. Para iterar: usar solo stack local desechable en GitHub Actions y cuentas sintéticas.
