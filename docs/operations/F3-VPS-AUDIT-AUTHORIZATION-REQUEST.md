# Fase 3 · Solicitud de autorización: auditoría de solo lectura de la VPS (2026-12-04)

**Estado: SOLICITUD. No autorizada. No se ha ejecutado nada en la VPS.** Este documento pide permiso para una única pasada de lectura; hasta que una persona responsable lo firme, la VPS no se toca y el QA de Fase 3 sigue en CI desechable.

## 1. Qué se pide

Ejecutar **una vez**, en la VPS, los tres scripts de solo lectura descritos en `F3-VPS-QA-CERTIFICATION-AUDIT.md`, y guardar su salida como evidencia:

| # | Orden | Qué toca | Qué imprime |
|---|---|---|---|
| 1 | `bash scripts/qa/f3-vps-preflight-readonly.sh` | `docker version`, `docker ps`/`ps -a`, `docker inspect` (metadatos y etiqueta de revisión de la app), `df`, `free`, `ss -ltnH` | nombres de contenedor, SHA de imagen, números de puerto, cifras de disco y memoria |
| 2 | `bash scripts/qa/f3-qa-isolation-compare-readonly.sh '<qa…>' '<prod…>'` | `docker inspect` de redes, montajes y puertos publicados | nombres de red/montaje compartidos, contadores |
| 3 | `F3_AUDIT_ALLOW_ENV_FINGERPRINT=1 bash scripts/qa/f3-qa-endpoints-compare-readonly.sh '<qa…>' '<prod…>'` | `docker inspect --format` del entorno de cada contenedor | **solo nombres de variables** y contadores; huella SHA-256 con sal aleatoria por ejecución, nunca impresa |

La lista de contenedores QA y producción la **escribe una persona**; los scripts no la adivinan. El script 3 es el único que lee entornos y por eso exige la bandera explícita: esta solicitud es esa autorización específica.

## 2. Operaciones permitidas y prohibidas

**Permitidas (solo lectura), exactamente las que usan los scripts:** `docker version --format`, `docker ps` y `docker ps -a` (nombre, estado, imagen), `docker inspect --format` (metadatos, redes, montajes, puertos publicados, entorno solo en el script 3), `df -h /`, `free -h` y `ss -ltnH` (solo números de puerto).

**Prohibidas durante la auditoría** (el test con Docker simulado comprueba que los scripts no las usan): `docker exec/run/start/stop/restart/rm/cp/logs`, cualquier conexión a base de datos o HTTP a producción, backups, migraciones, tests (ni suites completas: el 2026-11-28 una causó una caída), edición de archivos del servidor, cambios de firewall o de Squid, lectura de volúmenes o de archivos `.env`.

## 3. Riesgos y mitigaciones

| Riesgo | Mitigación | Riesgo residual |
|---|---|---|
| Que se impriman secretos | Los valores nunca salen del proceso; solo nombres y contadores. Test con valores centinela comprueba que ninguno aparece en la salida | La salida queda en el terminal y en el registro de la sesión: la persona revisa antes de pegarla |
| Que el entorno de producción quede expuesto a quien ejecute | `docker inspect` ya lo expone a cualquier usuario del grupo docker; el script no añade acceso | Ejecutar solo con la cuenta que ya administra producción |
| Carga sobre producción | Unas pocas llamadas a `docker inspect`; sin tests, sin consultas | Despreciable; se hace fuera de picos |
| Falso positivo (bloqueo por nombres internos iguales) | Los nombres internos de Docker y ajustes de baja entropía se listan para revisión, no bloquean | Revisión manual |
| Falso negativo (se cree aislado y no lo está) | La conclusión es **siempre** `NO-GO`; el kit no prueba aislamiento (datos sintéticos, DNS, firewall, secretos en archivos) | Las comprobaciones humanas de la sección 3 de la auditoría siguen siendo obligatorias |

## 4. Límites de la autorización

- Una sola ejecución, en una ventana acordada, con quien la autoriza presente o avisado.
- Sin escritura de ningún tipo; la salida se guarda **fuera** del repositorio de producción y sin valores.
- No autoriza a usar la VPS para QA, a crear contenedores QA, ni a cambiar la red o el firewall.
- No autoriza consultas SQL de medición (`supabase/ops/f3-readonly-measurements.sql`): esas necesitan **otra** autorización específica.

## 5. Condiciones de parada

Detener inmediatamente y registrar `BLOCKED` si ocurre cualquiera de estas:

1. Cualquier script imprime algo que parezca un valor (contraseña, clave, URL con credenciales, token). Se descarta la salida y se corrige el script antes de repetir.
2. Un script intenta o pide una operación de la lista prohibida.
3. Producción muestra carga alta o degradación durante la ventana.
4. El script 3 devuelve `RESULT=BLOCKED` (secreto o endpoint público compartido) o el script 2 informa de red, montaje o puerto compartido: se corta ahí, **no** se usa la VPS para QA.
5. Hay un contenedor desconocido en las listas o la persona no puede confirmar cuál es cuál.
6. Cualquier duda de quien autoriza.

## 6. Qué se entrega después

Un informe con la salida de los tres scripts (sin valores), la tabla de la sección 3 de `F3-VPS-QA-CERTIFICATION-AUDIT.md` actualizada fila por fila (`EVIDENCIADO` / `NO EVIDENCIADO` / `BLOQUEADO`) y la conclusión, que sigue siendo `NO-GO` hasta que una persona la cambie por escrito. Si algo falla, Fase 3 continúa solo con la evidencia de CI desechable.

## 7. Firma

| Campo | Valor |
|---|---|
| Autoriza | _pendiente_ |
| Fecha y ventana | _pendiente_ |
| Cuenta que ejecuta | _pendiente_ |
| Contenedores QA / producción listados | _pendiente (los escribe la persona)_ |
