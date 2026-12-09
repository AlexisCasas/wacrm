# Fase 3 · Auditoría de solo lectura para certificar un QA aislado en la VPS

**Estado: kit preparado y probado con Docker simulado en CI. NO se ha ejecutado en la VPS. No se ejecuta sin autorización específica de acceso de solo lectura.** Hasta que este documento esté completo y firmado, la VPS **no** se usa para QA de Fase 3 (todo el QA corre en CI desechable de GitHub Actions).

## Resultado del 2026-12-08: **NO-GO** (la VPS no se usa para QA)

Comprobado en solo lectura (`f3-vps-preflight-readonly.sh`, que concluye `CONCLUSION=NO-GO`, más `docker ps`, `uptime`, `free`, `df`):

- No hay ninguna pila de QA en ejecución. Las que existen están detenidas (`parity-qa`, `call03b2-qa`, `qa115`, otras ajenas a WACRM).
- `parity-qa` contiene datos reales de clientes y publica el puerto 55321: queda descartada, no se arranca ni se prueba contra ella.
- Producción: `ffaa1379`, sana. Carga 6,2 en 4 núcleos, sin swap, disco al 83 %: sin margen seguro para levantar otra pila.
- No se ejecutaron los scripts 2 y 3 (no hay pila de QA que comparar; el 3 lee entornos y exige autorización aparte).

Todo el QA de Fase 3 sigue en GitHub Actions. Para cambiar este resultado hace falta una pila nueva, creada desde migraciones y datos sintéticos, fuera de este servidor o con capacidad reservada, y completar la sección 3.

## 1. Qué se quiere demostrar

Que existe una pila de QA (app, base de datos, Auth, Storage) **sin ningún recurso compartido con producción** y con **solo datos sintéticos**, y que hay margen de recursos para no degradar producción. Ninguna comprobación de este documento prueba por sí sola el aislamiento; se necesitan todas, más la revisión humana.

Recordatorio: el 2026-11-28 una suite completa de tests en este servidor causó una caída. Ninguna parte de esta auditoría ejecuta tests, `docker exec`, `docker run/start`, backups ni migraciones.

## 2. Qué cubre cada herramienta (todas de solo lectura)

| # | Herramienta | Qué mira | Qué NO prueba |
|---|---|---|---|
| 1 | `scripts/qa/f3-vps-preflight-readonly.sh` | Docker, disco, memoria, contenedores activos y candidatos QA por nombre, metadatos de la app de producción (SHA de la imagen), puertos en escucha (solo números) | Que un nombre implique aislamiento |
| 2 | `scripts/qa/f3-qa-isolation-compare-readonly.sh 'qa…' 'prod…'` | Redes Docker, montajes (origen) y puertos publicados compartidos entre las dos listas | Credenciales, endpoints externos, red del host, firewall |
| 3 | `scripts/qa/f3-qa-endpoints-compare-readonly.sh 'qa…' 'prod…'` (nuevo) | Variables de entorno que identifican base de datos, Auth, Storage, buckets, JWT/claves, URLs, webhooks, Meta/WhatsApp, Sheets: **huella con sal** iguales entre QA y producción | Datos sintéticos, DNS, firewall, secretos en archivos o montajes |

El script 3 necesita leer el entorno del contenedor, por lo que exige `F3_AUDIT_ALLOW_ENV_FINGERPRINT=1` (autorización aparte). Nunca imprime valores: las URLs pierden usuario, contraseña, query y fragmento; todo se reduce a un SHA-256 con sal aleatoria por ejecución (no se imprime ni se guarda); la salida son **nombres de variables** y contadores. Cada variable se clasifica: **secreto** (JWT, claves, contraseñas, tokens) o **endpoint público** (URL/host con nombre de dominio con punto): un valor igual en ambos lados, o la misma clave copiada a otra variable, da `RESULT=BLOCKED` y código 3. Un **nombre interno** de Docker (`http://kong:8000`, `localhost`) o un ajuste de baja entropía (`POSTGRES_DB=postgres`) igual en ambas pilas es normal entre pilas separadas: se lista solo por nombre como `SHARED_INTERNAL_OR_PLAIN_SETTINGS_FOR_REVIEW` y exige confirmar a mano que las redes son distintas (script 2); no bloquea ni aprueba. Su test (`test-f3-qa-endpoints-compare-readonly.sh`) usa un Docker simulado y comprueba que: sin la bandera no se llama a Docker, ningún valor ni host llega a la salida, una base de datos o un JWT compartidos bloquean, y solo se invoca `docker inspect --format`.

Ejecución sugerida (una vez, con autorización, guardando la salida):

```bash
bash scripts/qa/f3-vps-preflight-readonly.sh
bash scripts/qa/f3-qa-isolation-compare-readonly.sh 'qa-app,qa-db,qa-auth,qa-storage' 'wacrm-app-1,<db prod>,<auth prod>,<storage prod>'
F3_AUDIT_ALLOW_ENV_FINGERPRINT=1 bash scripts/qa/f3-qa-endpoints-compare-readonly.sh 'qa-app,qa-auth' 'wacrm-app-1,<auth prod>'
```

Los nombres reales los verifica una persona; el script nunca los adivina.

## 3. Lista de comprobación por componente (evidencia requerida)

Cada fila necesita evidencia escrita (salida de los scripts o confirmación humana con fecha y persona). `NO-GO` por defecto.

| Componente | Evidencia necesaria | Estado |
|---|---|---|
| **Redes** | Redes Docker de QA distintas de las de producción (script 2); QA sin acceso a la red de producción; sin `network_mode: host` | NO EVIDENCIADO |
| **Servicios** | Contenedores QA con nombres/proyecto de Compose propios; ninguno compartido; política de reinicio que no reutilice volúmenes de producción | NO EVIDENCIADO |
| **Base de datos** | Instancia/volumen distintos; host:puerto:base distintos (script 3); usuario distinto; **origen sintético** (creada desde migraciones + fixtures, nunca de un dump de producción); caso conocido: `parity-qa` contiene datos reales de clientes y **no es válida** | NO EVIDENCIADO |
| **Auth** | URL, claves anon/service y secreto JWT distintos (script 3); usuarios solo sintéticos; correos de prueba en dominio inválido | NO EVIDENCIADO |
| **Storage** | Buckets y credenciales distintos; ningún montaje compartido (script 2); sin objetos reales | NO EVIDENCIADO |
| **Variables** | Ningún valor compartido (script 3); sin tokens de Meta/WhatsApp, Sheets, Shalom ni webhooks reales en QA; cualquier envío saliente desactivado o dirigido a un sumidero | NO EVIDENCIADO |
| **Separación de producción** | Puertos publicados distintos y solo en loopback (script 2); firewall del host verificado por una persona; **Squid :3128** (hallazgo MCP-01) revisado; sin rutas del proxy inverso hacia QA con el dominio de producción | NO EVIDENCIADO |
| **Recursos** | Margen de CPU, memoria y disco para QA **sin** degradar producción (script 1); límites de contenedor definidos; ventana acordada | NO EVIDENCIADO |
| **Rollback y corte** | Cómo apagar QA sin tocar producción; quién puede abortar | NO EVIDENCIADO |

## 4. Condiciones de parada (cualquiera impide usar la VPS para QA)

- Un valor compartido en el script 3, o un recurso compartido en el script 2.
- Datos de origen real en la base de QA (incluido `parity-qa`).
- QA con credenciales reales de Meta/WhatsApp, Shalom o Sheets, o con envío saliente activo.
- Margen de recursos insuficiente o producción con carga alta en el momento.
- Cualquier duda: se registra como `BLOCKED` y se sigue en CI desechable.

## 5. Límites del propio kit

No demuestra que los datos sean sintéticos, ni que el DNS o el firewall separen las pilas, ni que haya secretos en archivos o montajes, ni que Auth y Storage sean servicios distintos tras los mismos nombres. Esas son comprobaciones humanas de la sección 3. La conclusión del kit es siempre `CONCLUSION=NO-GO` hasta que las personas responsables lo cambien por escrito.
