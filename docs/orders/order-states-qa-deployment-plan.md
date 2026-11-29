# WACRM — Estados de Pedidos: auditoría PRE-DEPLOY y plan de QA y despliegue

Auditoría de **solo lectura** del 2026-11-29 (UTC). No se desplegó, no se construyó, no se ejecutaron pruebas, workflows ni migraciones, y no se
consultó ni modificó ninguna base de datos. Este repositorio es público: el documento omite dominios, rutas internas, identificadores y cifras
operativas.

**Decisión: `QA BLOCKED`.**

## 1. Objetivo

Definir la ruta más segura para el QA y el despliegue posterior de Estados logísticos y filtros de Cobranza en Pedidos confirmados e Inbox.
Producción es intocable en esta fase.

## 2. Contexto

| Referencia | Valor |
|---|---|
| Rama funcional | `feat/logistics-financial-inbox-filters-20261128` |
| SHA funcional publicado | `3dc4b9c3bf718af318bb4aff06043bb41a7f50dc` |
| Base | `2242fc4d60a66bc7eba2fa95f6df9e24db7fbb39` |
| Nota técnica de la funcionalidad | `docs/orders/logistics-financial-filters.md` (en la rama funcional) |

## 3. Estado de GitHub

* La rama funcional tiene **exactamente 1 commit** sobre la base (17 archivos). No arrastra cambios ajenos **respecto de producción**.
* `main` (`9178218d67d46ca2d37d50d57655d3484c8ef867`) es ancestro de la base y está **577 commits detrás**. No representa producción. Un PR
  contra `main` arrastraría 578 commits.
* No hay PR de la rama funcional ni ejecuciones de GitHub Actions para su SHA ni para la base: **sin validación en CI**.
* `feat/order-summary-voucher-templates-v2-20261128` está 2 commits por delante de la base. Si se despliega antes, la candidata debe rehacerse
  sobre la nueva base.

## 4. Estado de producción verificado

| Dato | Resultado |
|---|---|
| Imagen activa | `wacrm-app:customer-templates-2242fc4d` (la referencia histórica sigue vigente) |
| Image ID | `sha256:19ad04612a207503a4f9e88762d0994e8b6e8d7e996f6f73f6b0720054c44b5b` |
| Label de revisión | `2242fc4d60a66bc7eba2fa95f6df9e24db7fbb39` |
| Checkout de esa entrega en el servidor | mismo SHA, HEAD separado |
| Checkout principal de la aplicación en el servidor | `8d00e858`, 957 commits detrás de producción: **no usarlo como referencia** |
| Contenedor | en ejecución, `healthy`, 0 fallos consecutivos, 0 reinicios, sin OOM |
| Readiness | `GET /login` = 200, interno y público |
| Proxy (Caddy) | en ejecución, 0 reinicios; es compartido con otras aplicaciones |
| Reinicio del host | 2026-11-28 23:52 UTC, unas 2,5 h antes de la auditoría; causa NO VERIFICADA |
| Historial de migraciones de la base productiva | **NO VERIFICADO** (no se accedió a la base) |

El healthcheck y `/login` no prueban el acceso a la base de datos.

## 5. Alcance funcional aprobado

**Estados:** Confirmado, Procesados, En tránsito, En destino, No encontrado en Shalom, Finalizado.

**Cobranza:** Todos, Con saldo, Sin pagar, Pago parcial, Pagado.

**Pantallas:** Pedidos confirmados; Inbox para Logística/Supervisor autorizados.

Se deben preservar la precedencia de estados, la asociación pedido ↔ conversación, la selección del pedido representativo, la seguridad RLS, la
paginación y la búsqueda. El filtro técnico de integración con InkaClick no cambia.

## 6. Regla "Confirmado por defecto"

Un pedido confirmado sin información logística suficiente tiene `Estado = Confirmado`. No se genera información logística ficticia, no se crean
estados históricos, no se modifican pedidos antiguos y el estado se calcula con la información existente.

## 7. Defectos y bloqueos pendientes

Ninguno se corrigió en esta fase. Los defectos 1 y 2 se confirmaron leyendo el código, sin reproducirlos en ejecución.

1. **Chips desactualizados ocultan resultados correctos.** En `conversation-list.tsx`, el filtro del cliente descarta una conversación devuelta
   por el servidor si el chip en caché es antiguo y no coincide. Cambiar el filtro recarga la lista, pero no vuelve a leer los chips ya pedidos.
2. **Doble carga inicial del Inbox.** El efecto de carga depende de `orderFiltersEnabled`; al pasar de `false` a `true` (Logística/Supervisor)
   repite la consulta aunque no haya filtros activos.
3. **Versión de migración duplicada (nuevo).** `20261206000001_order_state_filters.sql` comparte versión con
   `20261206000001_order_item_type.sql`, ya presente en la base. El workflow `Migrations` rechaza duplicados y el registro de migraciones podría
   dar la nueva por aplicada. Requiere una versión nueva y única, y actualizar las referencias en código, tests y documentación.

## 8. Infraestructura QA encontrada

Todos los contenedores QA están **detenidos**. No se arrancó ninguno.

| Entorno | Contenido | Último estado | Valoración |
|---|---|---|---|
| `parity-qa` | Postgres, Auth, PostgREST, Storage, gateway; **sin aplicación** | detenidos con el reinicio del host | Incompleto; pertenece a la iniciativa de paridad/sincronización |
| `call03b2-qa` | Aplicación, Postgres, Auth, PostgREST, gateway, Graph API simulada | detenidos con el reinicio del host | Pertenece a WhatsApp Calling; imagen anterior a esta funcionalidad |
| `qa115` | Aplicación, Postgres, PostgREST, gateway | detenidos desde 2026-11-14 | Obsoleto |
| `search01-rpcqa` | Postgres, PostgREST | detenidos desde 2026-11-16 | Obsoleto para este fin |
| Ensayos `rc2` (restauraciones y rollback sin red) | Postgres, gateway, PostgREST, app anterior | detenidos | No son QA funcional; contenido de datos NO VERIFICADO |

* `parity-qa` y `call03b2-qa` tienen redes y volúmenes propios; los puertos publicados son solo de loopback; hay límites de memoria
  (aproximadamente 2 GB por stack según la suma de límites). La mayoría de los contenedores QA no tiene límite de CPU.
* No se encontró dominio ni ruta pública de QA en el proxy.

### Aislamiento: `QA ISOLATION BLOCKED`

* La configuración inspeccionada de `parity-qa` y `call03b2-qa` apunta a servicios internos o de loopback, sin redes compartidas con producción.
* Sus redes **no son `internal`**: nada impide la salida a internet.
* No se verificó el contenido de sus bases ni las credenciales o integraciones guardadas en ellas.
* Un ensayo antiguo tiene configurada la URL pública del Supabase productivo; está detenido y en una red sin salida. No debe reutilizarse.
* Ningún entorno existente corresponde a esta funcionalidad. **No usar ninguno.**

## 9. Evaluación de riesgos

| Riesgo | Nivel | Medida |
|---|---|---|
| Host único y compartido entre producción, Supabase y otras aplicaciones; sin swap; app productiva sin límites de CPU/memoria | Alto | No agregar QA ni builds en el host |
| Carga de 5 min cercana o superior al número de CPU durante la auditoría (4 vCPU; carga 1 min entre 6,3 y 7,9) | Alto | Idem; causa NO VERIFICADA |
| Migración con versión duplicada | Alto | Renumerar antes de cualquier validación |
| La composición productiva referencia archivos en directorios de trabajo de entregas y de QA anteriores | Alto | No borrar ni "limpiar" esos directorios |
| Una tarea programada diaria elimina imágenes sin contenedor creadas hace más de 24 h | Medio | Confirmar que la imagen de rollback sigue referenciada; una imagen cargada sin contenedor puede desaparecer |
| `main` desactualizado | Medio | Validar contra una rama base en el SHA productivo |
| Sin CI sobre la rama | Medio | PR en borrador contra esa base, cuando se autorice |
| Repositorio público: los artefactos y documentos son visibles | Medio | Solo configuración sintética de QA en builds y artefactos |

### Capacidad medida

4 vCPU; 16 GB de RAM con unos 9,6–9,9 GB disponibles; sin swap; disco de 193 GB con 40 GB libres (80 % usado); inodos al 17 %. La memoria
alcanzaría para un stack QA; la carga de CPU no demuestra margen prudente.

## 10. Comparación de alternativas

No hay evidencia de precios: los costos adicionales quedan **NO VERIFICADOS**.

| Criterio | A. QA externo (+ GitHub Actions) | B. QA en la VPS | C. GitHub Actions + QA aislado en la VPS |
|---|---|---|---|
| Viabilidad | Sí; proveedor por decidir | No hoy: aislamiento bloqueado | Condicionada a crear un stack nuevo y demostrar aislamiento |
| Requisitos | Proyecto Supabase y hosting de la app separados, datos sintéticos | Stack nuevo, red sin salida, límites | Lo de B más adaptar el workflow de imagen |
| Recursos | Fuera del host productivo | Unos 2 GB y CPU del host, más build | Unos 2 GB y CPU del host; build fuera |
| Impacto en producción | Ninguno esperado | Competencia por CPU, RAM y disco | Menor que B, no nulo |
| Riesgo de caída | Muy bajo | Medio/alto | Medio |
| Costo adicional | Posible; NO VERIFICADO | Sin servicio nuevo evidenciado | Sin servicio nuevo evidenciado; minutos de Actions NO VERIFICADOS |
| Complejidad | Media | Media/alta | Alta |
| Rollback | Eliminar el entorno | Manual, en host compartido | Manual, en host compartido |
| Ventajas | Aislamiento físico | Cercano a producción | Build reproducible fuera del host |
| Desventajas | Configuración inicial; paridad de versiones a cuidar | Build y ejecución junto a producción | Mantiene el riesgo de ejecución en el host |

## 11. Recomendación técnica: **A. QA externo**, con GitHub Actions para la validación automática

Es la única alternativa que no compite con producción por recursos ni depende de demostrar aislamiento en el mismo host. Debe usar datos
sintéticos, ninguna credencial productiva, integraciones apagadas o simuladas (WhatsApp, Flows, Shalom, InkaClick, cron) y las mismas versiones
principales de Postgres y PostgREST que producción.

### GitHub Actions

| Workflow | Qué ofrece | Adaptación |
|---|---|---|
| `ci.yml` | Overlay de despliegue, contrato de Calling, lint, typecheck, tests y build | Ninguna si hay PR (cualquier base). `push` solo en `main`; sin disparo manual |
| `migrations.yml` | Reproduce todas las migraciones en Postgres temporal y verifica el esquema | Se dispara en PR que toca `supabase/**`. Falta una verificación SQL de las 4 funciones, permisos y RLS |
| `wacrm-qa-candidate-image.yml` | Imagen QA como artefacto, sin despliegue | **Requiere adaptación**: solo acepta ramas de Calling, se dispara desde `main` y fija URL y huella de clave de otro QA |
| `ops-blue-green-lab.yml` | Laboratorio de cambio y rollback blue/green | Solo se dispara si cambia `ops/deploy/**`; no necesita cambios para esta funcionalidad |

Las variables `NEXT_PUBLIC_*` se fijan al construir: **la imagen QA no es la imagen productiva**. `wacrm-candidate-image.yml` exige el HEAD de
`main`, así que hoy no sirve para esta candidata.

Siguen necesitando un entorno QA: RLS por rol con sesiones reales, las rutas `rpc` con PostgREST, chips y filtros en el navegador, realtime,
paginación y búsqueda combinadas, y rendimiento.

## 12. Plan de pruebas

1. **CI:** lint, typecheck, tests, build y reproducción de migraciones. Añadir tests de regresión para los defectos 1 y 2.
2. **SQL:** cada rama de la precedencia; fallback a Confirmado; pedido sin fila financiera; varios pedidos por conversación.
3. **Seguridad:** Logística y Supervisor ven; Comercial, viewer, sin área y flag apagado reciben vacío; otra cuenta no ve nada; `anon` sin
   `execute`.
4. **Pedidos:** cada Estado y Cobranza, combinaciones, búsqueda, "En abandono", cursor, "cargar más", parámetros inválidos.
5. **Inbox:** filtros y chips, resultado más allá de la primera página, búsqueda en todas sus ramas, tags, no leídos, realtime, eventos de
   logística/envío/pago, cambio de filtro con chips en caché, una sola carga inicial sin filtros.
6. **Regresión:** el filtro de integración InkaClick y el Inbox de usuarios sin acceso se comportan igual.
7. **Rendimiento:** `EXPLAIN` con volumen sintético en QA. Las mediciones de la nota técnica son sintéticas y no se repitieron aquí.

## 13. Estrategia de migración

* Renumerar y volver a validar en Postgres temporal.
* Antes de autorizar: verificar en solo lectura el historial de migraciones productivo y que exista `order_logistics_access`
  (**NO VERIFICADO**).
* La migración es transaccional y solo crea o reemplaza funciones `SECURITY INVOKER` y ajusta permisos; no toca tablas ni datos.
* No envía `notify pgrst`: comprobar que PostgREST ve las funciones tras aplicarla.
* Aplicarla **antes** que la aplicación; el código anterior no usa las funciones nuevas.

## 14. Estrategia de despliegue (requiere autorización separada)

1. Congelar el SHA candidato y confirmar que la base sigue siendo la imagen productiva.
2. Construir la imagen **fuera** del servidor y verificar su revisión y checksum. Falta definir el workflow productivo.
3. Respaldo verificado y registro de la imagen e ID actuales.
4. Aplicar la migración y verificar las funciones.
5. Cambio blue/green con el procedimiento vigente (`ops/deploy/`).
6. Verificar health, readiness con base de datos, errores del proxy y una prueba funcional por rol.

## 15. Condiciones de rollback

Volver a la imagen anterior si falla health o readiness, aparecen errores 5xx/502, el Inbox o Pedidos no cargan, se ocultan conversaciones, un rol
no autorizado ve estados, o el tiempo de carga o el uso de recursos se degradan claramente.

* **Aplicación:** volver a `wacrm-app:customer-templates-2242fc4d` (o la imagen vigente justo antes del despliegue). No requiere revertir la
  migración.
* **Migración (opcional, después de revertir la aplicación):**

```sql
drop function public.inbox_conversations_by_order_state(uuid,text,text),
  public.inbox_conversation_order_states(uuid,uuid[]),
  public.confirmed_orders_by_ui_status(uuid,text,text),
  public.order_ui_status(text,text,text,text,text);
```

## 16. Checklist de autorización

- [ ] Defectos 1 y 2 corregidos con tests
- [ ] Migración renumerada
- [ ] `ci.yml` y `migrations.yml` en verde sobre el SHA candidato
- [ ] Verificación SQL de funciones, permisos y RLS
- [ ] QA externo aprobado, con aislamiento demostrado
- [ ] Plan de pruebas completado
- [ ] Historial de migraciones productivo verificado
- [ ] Imagen construida fuera del servidor y verificada
- [ ] Respaldo e imagen de rollback confirmados
- [ ] Autorización explícita del propietario para desplegar

## 17. Pendientes y decisiones

* Elegir proveedor de QA externo y aprobar su costo (NO VERIFICADO).
* Autorizar la corrección de los tres bloqueos en una fase aparte.
* Autorizar una rama base en el SHA productivo y un PR en borrador para disparar CI.
* Definir el orden respecto de otras ramas pendientes sobre la misma base.
* Decidir cómo construir la imagen productiva fuera del servidor.
* Revisar aparte la carga del host y las referencias de la composición a directorios de trabajo de entregas anteriores.

## 18. Fecha y evidencias de auditoría

**Fecha:** 2026-11-29, alrededor de las 02:25 UTC.

| Evidencia | Método (solo lectura) |
|---|---|
| Contenedores, imágenes, redes, volúmenes | `docker ps -a`, `images`, `network`, `volume`, `inspect` (variables: solo nombres y hosts) |
| Readiness | un `GET /login` interno (`docker exec` puntual) y uno público |
| Capacidad | `nproc`, `/proc/loadavg`, `free`, `df`, `ps` puntual |
| Tareas programadas | lectura de las definiciones de cron |
| GitHub | API de comparación, ramas, PR y ejecuciones; clon superficial fuera de los checkouts existentes |
| Código, migración y workflows | lectura en los SHA indicados |

No se leyeron logs extensos, archivos `.env` ni tablas. No se verificó el contenido de ninguna base de datos.
