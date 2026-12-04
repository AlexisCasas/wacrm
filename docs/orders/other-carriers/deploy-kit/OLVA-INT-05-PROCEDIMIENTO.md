# OLVA-INT-05 — Candidato y procedimiento para Claude Code

## Identidad y alcance

El candidato usa el código validado en `759305fb50b8364ac64452460580245403ec3c2f` y contiene como ancestro la base productiva auditada `0ceb530366311ea54ade75bdbe5c5055309959a3`. El paquete incluye la imagen linux/amd64, las 18 migraciones del bloque Olva, sus manifiestos, el inventario SHA-256 de todas las migraciones, este procedimiento y sumas SHA-256. El índice productivo 1B es independiente y debe conservarse.

La imagen se construye con los controles públicos de Olva habilitados. Los valores `NEXT_PUBLIC_*` se incorporan al compilar y están enumerados en el manifiesto. Las operaciones efectivas dependen además de los flags del servidor y los permisos de cada cuenta. El envío de WhatsApp fue probado con transporte simulado en INT-04.

El usuario indicó que el preflight y despliegue se ejecutarán **sin crear backup o respaldo**. Registrar esta condición en el informe. Una reversión de la imagen no deshace las migraciones ni recupera datos que se hubieran modificado.

## Preflight en VPS — solo lectura

1. Identificar el release, el image ID y el contenedor reales, su salud, reinicios, disponibilidad de disco y configuración efectiva, sin imprimir secretos. Comparar el release con `0ceb5303`; detenerse si se detecta un release distinto y comunicar la diferencia.
2. Confirmar el origen y el SHA-256 del paquete y ejecutar `sha256sum -c SHA256SUMS` desde la carpeta extraída. Verificar manifiesto, source SHA, arquitectura y los checks de GitHub de INT-04.
3. Comprobar la configuración pública de producción contra la huella `PUBLIC_BUILD_CONFIG_SHA256` del manifiesto. Esta es la huella de URL Supabase, clave pública anon, URL del sitio y locale, en ese orden, separados y terminados por NUL. Comparar en el VPS sin mostrar sus valores. No cargar la imagen si la huella no coincide.
4. Inventariar el ledger real de migraciones y el esquema efectivo. Contrastar versiones y hashes de todas las migraciones previas y del bloque Olva con los manifiestos del paquete. Identificar si existe `schema_migrations`, registros `.applied`, o ambos. No asumir que un archivo local equivale al estado real. Comprobar propietario y privilegios del ejecutor, locks, sesiones, transacciones largas y validez del índice 1B. Cualquier versión con hash incompatible, estado parcialmente aplicado o esquema divergente detiene la operación para diagnóstico.
5. Registrar el estado de H1/H2/H3, frecuencia y parámetros del proceso Shalom y sus flags efectivos, estado de circuitos, permisos y trabajos programados. Identificar los flags manuales de servidor y el flujo actual de despliegue. No revelar valores secretos.
6. Informar el resultado y las migraciones pendientes en orden antes de ejecutarlas. Si los datos de producción requieren decisiones adicionales o existe una condición distinta de la auditada, detenerse y presentar el hallazgo.

## Despliegue controlado — etapa posterior

Tras autorizar OLVA-DEPLOY-01 y obtener preflight satisfactorio, aplicar exclusivamente las migraciones pendientes del bloque `20261222000000` a `20261222000017`, en orden. Antes de cada archivo verificar su hash frente al manifiesto. Usar `psql -X -v ON_ERROR_STOP=1`, tiempos de espera limitados y el propietario compatible con los objetos. Los archivos ya incluyen `BEGIN/COMMIT`, aplicar cada archivo una vez y registrar versión, hash, hora y resultado inmediatamente. Si falla un archivo, detenerse, inspeccionar el estado y registrar el resultado antes de cualquier reintento. No usar `db push` ni volver a aplicar migraciones históricas.

Cargar la imagen verificada con `docker load`, contrastar image ID, plataforma y etiqueta de revisión con el manifiesto, y desplegarla mediante el procedimiento real del servicio, preservando variables, volúmenes y cron existentes. Conservar la imagen anterior para reversión de aplicación. Activar únicamente los flags de servidor necesarios para la funcionalidad autorizada y registrar los cambios por nombre. Las opciones de interfaz ya están fijadas en la imagen.

Validar salud, inicio de sesión, aislamiento entre Shalom y agencia manual, estado de pendientes, permisos y comportamiento del cron Shalom. Utilizar datos sintéticos autorizados para acciones de escritura. Un envío real de WhatsApp requiere autorización específica. En caso de regresión crítica, detener cambios y restaurar la imagen previa y sus flags cuando corresponda. La reversión de base de datos requiere diagnóstico y decisión expresa.

Reportar `OLVA_DEPLOY_01=PASS/PARTIAL/BLOCKED`, release e image ID, migraciones aplicadas y omitidas con sus hashes, flags por nombre, salud, resultados y cualquier limitación. La ejecución sin respaldo no permite prometer una restauración completa de la base de datos.
