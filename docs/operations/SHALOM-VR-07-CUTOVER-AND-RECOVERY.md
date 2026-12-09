# SHALOM-VR: plan de corte y recuperación (NO EJECUTADO)

Requiere una confirmación específica del propietario antes de cada fase productiva. La evidencia de CI, el SHA y el digest de la imagen van en un comentario del PR #313.

Decisión del propietario (2026-12-09): **no se crean backups nuevos**.

## Qué cambia en producción

- 11 migraciones `20270115000000`-`000010`. Al aplicarse **no insertan, modifican ni borran filas**: añaden 2 columnas (apagadas), 5 tablas, funciones nuevas y 1 trigger; redefinen 4 funciones existentes.
- Con VR apagado esas 4 funciones y el trigger se comportan como antes (las diferencias exigen una activación de reemplazo o la cuenta encendida).
- Una imagen nueva. Ninguna variable ni indicador cambia en el despliegue.

## Fase 1: despliegue con VR apagado

1. Preflight en solo lectura (GO/NO-GO): PR en el SHA validado y CI verde; contenedor vivo = `flow01-late-reply-67144829424d`, sano; sin objetos VR en la base; md5 de las 4 funciones sin cambios; checksum y compatibilidad de la imagen; imagen anterior presente; cron Shalom respondiendo; 5xx, disco, memoria; carga a 1 y 15 min por debajo de 6.
2. Aplicar, en horario de poco tráfico y en **una sola transacción**, como `supabase_admin`:

```bash
cat supabase/migrations/202701150000*.sql | docker exec -i -e PGOPTIONS='-c lock_timeout=5s -c statement_timeout=60s' supabase-db psql -U supabase_admin -d postgres -X -v ON_ERROR_STOP=1 -1 -f -
```

   Si falla (incluido `lock timeout`) no queda nada aplicado: **detenerse**, sin reintentar en bucle.
3. `NOTIFY pgrst, 'reload schema'`; verificar propietarios, permisos, 5 tablas, 2 columnas en `false`.
4. Observar con la imagen anterior (pagos, logística, envíos de voucher, inbox) antes de seguir.
5. `docker load` de la imagen verificada y `deploy.sh --execute <imagen>` (azul/verde, contenedor anterior aparcado), con la misma ventana segura que FLOW-01.
6. Observar al menos 30 minutos: salud, 5xx, webhooks pendientes, cron Shalom, errores de Pagos y logística.

## Fase 2: activación (otra autorización)

Una cuenta, por pasos: vista previa → escritura → activación → cambio de destino. Exige variables de entorno e indicador de cuenta. **El primer reemplazo real es el punto de no retorno** (ver abajo).

## Recuperación: qué existe de verdad

| Momento | Mecanismo | Alcance | Qué NO recupera |
|---|---|---|---|
| Falla la migración | Transacción única | Nada queda aplicado (probado con fallos inyectados y bloqueo) | — |
| Falla la imagen | `rollback.sh` (contenedor anterior) | Solo la aplicación; la app anterior funciona sobre el esquema nuevo | No toca la base |
| Hay que quitar el esquema, VR sin usar | `supabase/release/shalom-vr-recovery.sql` como `supabase_admin` | Esquema idéntico al anterior (definiciones, propietarios, permisos; probado) | No restaura datos |
| VR ya usado | Apagar variables e indicadores y conservar el esquema | Detiene nuevos reemplazos | No deshace reemplazos: el SQL de recuperación **se niega** a ejecutarse |

La reversión de imagen **no** es una recuperación de PostgreSQL.

## Riesgos de operar sin backup nuevo

- El último volcado conocido es del **2026-11-30**. Restaurarlo perdería todo lo posterior (pedidos, mensajes, pagos, guías). No es una opción de reversión de este cambio.
- No hay respaldo automático ni recuperación a un punto en el tiempo (`archive_mode=off`).
- Un fallo de disco, un error manual o un defecto no detectado que escriba datos erróneos no tendría recuperación.
- Tras el primer reemplazo, deshacerlo exige corrección manual; el historial (V1, activación, eventos) se conserva, pero no hay procedimiento probado para revertirlo.
