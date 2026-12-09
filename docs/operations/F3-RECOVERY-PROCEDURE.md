# Fase 3: respaldo, restauración y vuelta atrás

**Estado (09/12/2026):** procedimiento escrito y ensayado solo con datos sintéticos. **No hay recuperación productiva demostrada.** Nada de
esto se ejecuta sobre producción sin autorización expresa del dueño.

## Evidencia existente (revisada en solo lectura)

| Evidencia | Qué demuestra | Qué no demuestra |
|---|---|---|
| `/opt/backups/wacrm/pr188-predeploy-20261130T203847Z/postgres.dump` (30/11), checksums de base y globales verificados el 09/12 | El archivo está íntegro | Que restaura; no contiene nada posterior al 30/11 |
| `storage.tar.partial` en la misma carpeta | Nada: la copia de archivos quedó **incompleta** | Recuperación de vouchers y evidencias |
| `rc2-restore-lab-v2-224852` (21/11) | Una restauración aislada llegó a terminar sin errores tras varios intentos fallidos (roles y propietario de triggers) | Restauración del esquema actual |
| Contenedores `wacrm-app-1-prev-*` | Se puede volver a la imagen anterior | No revierte la base ni los archivos |

## Procedimiento (requiere autorización)

1. **Ventana:** pausar cron y envíos, o aceptar que lo escrito después del volcado se pierde al volver atrás.
2. **Base:** `F3_BACKUP_AUTHORIZED="<quién, cuándo>" bash scripts/release/f3-db-backup.sh supabase-db <carpeta-vacía>`
3. **Archivos (Storage):** copiar el volumen completo de Storage a la misma carpeta y registrar su checksum. Debe terminar; un `.partial` no sirve.
4. **Configuración:** variables de la aplicación y del stack, Caddyfile e identificador de la imagen en ejecución.
5. **Copiar fuera del servidor** y restaurar en **otro equipo**: `bash scripts/release/f3-db-restore-verify.sh <carpeta> <contenedor-aislado> <base-nueva>`
6. **Verificar:** checksums, restauración sin errores, mismos conteos, y una muestra de archivos de Storage abierta desde la base restaurada.
7. **Compatibilidad:** aplicar las migraciones de Fase 3 sobre esa copia, en orden, y revisar que ninguna tabla previa cambie de filas.

Capacidad: el volcado de base pesa ~370 MB; Storage superaba 5,7 GB el 30/11 y el disco productivo estaba al 84 %.

## Si falla el despliegue

1. **Aplicación primero:** volver al contenedor anterior. Las migraciones de Fase 3 son aditivas y todo nace apagado, así que la imagen anterior
   debe seguir funcionando con ellas. Verificar en el entorno aislado antes de confiar en esto.
2. **Base, solo si hay daño de datos:** no existen migraciones inversas. La vuelta atrás es restaurar el respaldo previo en una base nueva y
   apuntar el stack a ella. Se pierde todo lo escrito después del respaldo: decisión del dueño.
3. **Índices concurrentes:** seguir `F3-CONCURRENT-INDEXES-PROCEDURE.md`.

## Lo que falta para dar la recuperación por demostrada

Autorización para crear un respaldo actual, un equipo aislado con disco suficiente, la restauración completa (base y archivos) verificada allí y
el tiempo medido de recuperación.
