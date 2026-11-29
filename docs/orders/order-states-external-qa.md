# Estados de Pedidos: QA externo efímero (A1)

**Estado: bootstrap y suite funcional aprobados; QA de volumen habilitado para la siguiente ejecución, pendiente de resultado.** La suite funcional y el aislamiento del navegador pasaron en GitHub Actions #46263311743 (`cf933ef2a41e39dd05e5fd3c1671de917da4b4bd`). El QA de volumen aún no tiene `PASS`.

Candidato: `e4ec5c6143c2596e0ede60c1befb05133c8bfa92` (PR 184). Rama QA publicada: `qa/order-states-external-20261129`. Bootstrap aprobado: GitHub Actions #46240590688, commit `c28b4b1860d886f054d2b45a451d2194d2dc00b9`.

Único destino admitido: runners de GitHub (`ubuntu-24.04`) mediante `.github/workflows/order-states-qa.yml`. No se admite Codespaces, equipo local
ni VPS.

> **Publicar la rama ejecuta el workflow.** Cualquier push a esa rama inicia una ejecución, sin aprobación adicional. Autorizar la publicación es
> autorizar el bootstrap.

## 1. Servicios

Docker Compose propio, sin Supabase CLI y sin `db reset`.

| Servicio | Imagen | Listo cuando |
|---|---|---|
| db | `supabase/postgres:17.6.1.136` (datos en `tmpfs`) | `pg_isready` |
| auth | `supabase/gotrue:v2.189.0` | `/health` en 9999, y existen `auth.users`, `auth.identities`, `auth.uid()` |
| storage | `supabase/storage-api:v1.60.4` | `/status` en 5000 (con `node`), y existen `storage.buckets`, `storage.objects` |
| rest | `postgrest/postgrest:v14.12` | `/ready` del servidor de administración (3001), consultado desde `runner` |
| gw | `caddy:2-alpine` | `/qa-health` |
| app | imagen construida en la ejecución | `/login` responde 200 |
| runner | Playwright 1.55.0 + `psql` | en ejecución |

Orden: db → contraseñas de roles → auth y storage → migraciones → rest → gw y app. `max-rows` de PostgREST: 1000.

**Realtime no forma parte del stack** (el gateway responde 503).

## 2. Etapas del QA externo y primera suite funcional

`QA_PHASE=functional` selecciona pruebas mediante `QA_SUITE`. En este cambio el único job es `QA_SUITE=volume`, con 3.000 pedidos sintéticos adicionales y un chat antiguo. Se ejecutan B0–B6 y, si pasan, aislamiento del navegador más `volume.spec.mjs`. La suite funcional ya aprobó en la ejecución #46263311743 y no se repite en este job. Cada etapa falla en cerrado y ninguna se ejecuta si la anterior no pasó.

| Etapa | Red | Comprueba | Si falla |
|---|---|---|---|
| B0 prepare | Abierta, **sin credenciales** | Máquina efímera y vacía, sin `.env*`; imágenes y builds; control positivo de las sondas | NO-GO: guardas o build |
| B0b seal | Build sin red | Claves de un solo uso; clave anónima en la app | NO-GO |
| B1 configuración | Contenedores sin red | `compose config`, invariantes, `caddy validate`, imagen sin secretos | NO-GO |
| B2 seguridad | Cerrada | Firewall; db, runner e imagen de la app no salen | NO-GO de seguridad: no continuar |
| B3 arranque | Cerrada | Auth y Storage sanos, objetos creados, sin salida | Corregir arranque |
| B4 migraciones | Cerrada | `public` vacío, todas las migraciones, `verify-schema.sql` | Corregir secuencia |
| B5 aplicación | Cerrada | rest, gw, app; los siete servicios sin salida | NO-GO si hay salida |
| B6 datos | Cerrada | Usuarios, semilla, `verify.sql` (RLS y oráculo) | Corregir datos o hallazgo funcional |
| Pruebas | Cerrada | Aislamiento del navegador y suite de volumen | NO-GO ante un fallo |

La suite funcional ya aprobó en GitHub Actions #46263311743. Esta ejecución QA revisada habilita exclusivamente volumen. Su cobertura incluye paginación completa, chat antiguo fuera de la primera página y mediciones de tiempo sin umbral; ningún resultado concede autorización productiva.

## 3. Protección contra ejecución indebida

* Identidad: GitHub Actions, runner `github-hosted`, repositorio, evento, rama y rutas del runner.
* Hechos de la máquina: usuario `runner`, `sudo` sin clave y arranque hace menos de 2 h; no se exige un fabricante de hardware específico.
* Docker: sin variables que redirijan el cliente, contexto `default`, socket local, daemon con el nombre de la máquina, sin Swarm.
* Primer paso: ningún contenedor, volumen, proyecto Compose, red propia, puente QA ni servicio en los puertos habituales.
* Pasos siguientes: marca de la misma ejecución; ningún contenedor ni red ajenos.

Son comprobaciones en bash: quien modifique los scripts puede saltarlas. **Todo cambio en `qa/order-states/` se revisa antes de publicarlo.**

## 4. Fase con red abierta y credenciales

B0 descarga imágenes y ejecuta `npm ci` y el build del candidato (incluidos scripts de instalación de dependencias) con salida a internet.

**Mientras tanto no existe ninguna credencial del QA.** La app se compila con un marcador público en lugar de la clave anónima. Después,
`seal.sh` genera las claves y sustituye el marcador en un build `--network none` (`seal.Dockerfile`); si el marcador no aparece o sobrevive,
la ejecución falla. A partir de ahí no se descarga nada.

Por qué no puede usar credenciales productivas:

* El workflow no referencia `secrets` ni `environment`; permisos `contents: read`; el checkout no persiste credenciales.
* Se rechazan archivos `.env*` (salvo `*.example`) y variables de credenciales en el entorno.
* El build con red recibe solo cuatro `NEXT_PUBLIC_*`: URL internas, el marcador y el idioma.
* Las claves se crean en `RUNNER_TEMP`; los JWT caducan en 2 h.
* B1 comprueba que la imagen no contiene la clave de servicio, las claves de cifrado y Meta, el secreto JWT ni las contraseñas. Primero exige
  encontrar la clave anónima (control positivo). Cualquier otro resultado, incluido no tener `sh` o `grep`, una estructura distinta de `/app` o un
  error de búsqueda, es NO-GO con su código.

Límite: lo anterior no impide que código de terceros alterado en B0 modifique la imagen que luego recibe claves del QA; esas claves solo sirven
dentro de la red aislada. El runner tiene sus propios tokens de GitHub; no se pasan al build.

## 5. Aislamiento

Red `internal` sin IPv6; sin puertos publicados, privilegios ni socket; en el host, `DROP` de todo lo que entre desde el puente QA y de todo
reenvío hacia o desde fuera, puesto antes de crear servicios.

| Comprobación | Alcance |
|---|---|
| Configuración (`inspect`, puertos, `docker-proxy`, reglas presentes) | los siete servicios |
| Sonda en el espacio de red de cada servicio: DNS, TCP IPv4/IPv6, HTTPS, metadatos, host (puerto real y SSH) | los siete servicios |
| Imagen de la app antes de arrancar el servidor | app |
| Navegador: HTTP, IP, IPv6 y WebSocket | runner |

La sonda tiene tres resultados (alcanzado, bloqueado, no concluyente) y solo "bloqueado" aprueba; un TCP rechazado cuenta como alcanzado. Antes de
cada bloque comprueba que resuelve y conecta con `db`.

Límites: la sonda demuestra lo que la red permite, no lo que cada binario intenta. IPv6, metadatos y host no tienen control positivo en red
abierta. En el navegador un tiempo agotado cuenta como bloqueo y no hay control positivo de WebSocket.

## 6. Evidencia

Solo texto redactado: logs de servicios, migraciones, pruebas, digests de imágenes y un resumen (estado, duración y título de cada prueba).
**No** se publican capturas, trazas, videos, `results.json` ni archivos `.env`. La redacción usa los secretos de `qa.env` y `app.env` y patrones;
falta alguno o sobrevive uno y se descarta todo. No es una garantía absoluta. Si falla B0 o B0b no se sube artefacto: se lee el log del paso.
El repositorio es público.

## 7. Datos y simulaciones

48 pedidos (6 estados × 4 situaciones de cobranza × 2), 10 chats sin pedido, 2 con varios pedidos, 1 en abandono, otra cuenta y una con el flag
apagado. Volumen: 3.000 pedidos más un chat antiguo. No hay servicios mock: Shalom y cobranza se simulan escribiendo en la base; InkaClick,
WhatsApp y Flows apagados. Workers e integraciones no se prueban.

## 8. Cobertura funcional aprobada y volumen pendiente de ejecución

SQL: permisos de `anon`, RLS por usuario y cuenta, oráculo y todas las combinaciones Estado × Cobranza. API: combinaciones, cursor, búsqueda, RPC
por rol. Pantalla: Pedidos (filtros, limpiar, En abandono), acceso denegado, carga única, chips, filtros, búsqueda y cambios externos del Inbox.
Volumen (habilitado para este job): paginación completa, chat fuera de la primera página y tiempos sin umbral.

Por el routing de conversaciones: Logística ve los 51 chats sintéticos con pedido y **no** los 10 chats sin pedido de etapa comercial. Supervisor puede ver ambos; en chats sin pedido no debe mostrar chips de Estado ni Cobranza. Los tests funcionales reflejan esta regla.

## 9. Pendiente

* **Realtime: no validado ni cubierto.**
* **Reconexión y resincronización: no validadas ni cubiertas.**
* Etiquetas y filtro de integración InkaClick (regresión); paginación del Inbox sin filtros; búsqueda por teléfono, DNI y mensajes;
  Estado + En abandono; eventos de ventana; umbrales de rendimiento, `EXPLAIN`, concurrencia; migración sobre datos previos.
* Imágenes por etiqueta, no por digest; paquetes del contenedor de pruebas sin lockfile.

## 10. Sin confirmar hasta ejecutar

`wget` dentro de la imagen de Auth (base Alpine) y que Auth migre antes de servir; ruta `/status` de Storage; Storage sin PostgREST al arrancar;
`/ready` de PostgREST 14.12; que la imagen de Postgres traiga la publicación `supabase_realtime`; dependencias de cada migración respecto de Auth y
Storage; roles ARIA de los selectores; hardware, volúmenes y variables reales del runner; que el build de la app acepte el marcador y que este
quede en archivos reemplazables.

Confirmado leyendo el código fuente de Storage v1.60.4: migra al arrancar, y acepta `FILE_STORAGE_BACKEND_PATH`, `TENANT_ID`,
`AUTH_JWT_SECRET` y `ENABLE_IMAGE_TRANSFORMATION`.

## 11. GO / NO-GO

**GO para publicar una actualización QA:** diff revisado, validación estática y autorización explícita, sabiendo que cada push ejecuta el workflow. Este cambio habilita exclusivamente la suite de volumen; no autoriza producción.

**Bootstrap aprobado:** B0–B6 y aislamiento del navegador en verde, evidencia sin secretos. No equivale a `QA PASS`.

**NO-GO inmediato:** cualquier salida de red, secreto en la imagen o en la evidencia, guarda que permita una máquina no vacía.

**`QA PASS`:** además, suites funcional y de volumen en verde, pendientes ejecutados o aceptados por el propietario y checks del candidato en PASS.
El despliegue se autoriza aparte.
