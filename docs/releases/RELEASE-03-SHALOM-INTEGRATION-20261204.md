# RELEASE-03 sobre SHALOM-FIX-ABC

Base de integración `7ade26f42d2acd247247087da552f0ed705532e4`, reportada activa en producción el 04/12/2026. Este registro describe la integración en GitHub; el estado de producción debe volver a verificarse antes del despliegue.

RELEASE-03 reúne la foto de embalaje manual de Olva, el marcador de pago pendiente durante 24 horas para los nodos autorizados y la búsqueda exacta de DNI de pedido en Inbox. Conserva las correcciones de Shalom A/B/C y el inventario de las 18 migraciones Olva anteriores.

La versión `20261223000000` pertenece a la migración Shalom de prioridad, reportada aplicada en producción. La migración de evidencia de embalaje de RELEASE-03 se renombra a `20261223000003_manual_packaging_evidence.sql` sin alterar su contenido. Las nuevas migraciones se aplican en orden `20261223000001`, `20261223000002`, `20261223000003`, después de verificar los registros, hashes y dependencias productivas. No volver a ejecutar migraciones anteriores.

Según el informe operativo, los avisos Shalom están habilitados desde las 17:29 Lima; incluye avisos de llegada y recordatorios de día 15. La integración no cambia ese flag ni autoriza nuevos cambios de Flow o activaciones. Antes de desplegar, Claude Code debe comprobar versión, configuración pública, flags, migraciones, carga y compatibilidad con el temporizador RELEASE-03 anterior. La construcción del candidato no despliega ni activa nada.

CI incluye regresiones Shalom, pruebas de migraciones y QA aislado de Olva, pago pendiente y búsqueda DNI. La fecha de llegada de tres pedidos permanece pendiente de revisión productiva separada. La ausencia de backup fue indicada por el usuario para el procedimiento de despliegue; conservar y verificar el mecanismo de reversión de imagen, que no revierte migraciones.
