# WACRM / Google Sheets — decisión funcional y evidencia (2026-12-05)

**Estado:** criterio funcional en evaluación, sin código implementado ni modificación de producción.

## Principio acordado

**Google Sheets es la fuente de verdad para el reporte y los ajustes que el cliente realiza deliberadamente allí.** PostgreSQL/WACRM conserva autoridad sobre el funcionamiento operativo de pedidos, pagos, mensajes, logística, estados y accesos. **No** sobrescribir cambios de la hoja con PostgreSQL ni importar cambios del reporte a pedidos operativos sin contrato de negocio expreso. Toda diferencia requiere clasificación, no aceptación automática. El cliente puede haber realizado cambios legítimos: no inferir sabotaje o borrado accidental.

## Hallazgos observados (cifras de una lectura puntual, no estado actual garantizado)

- Exportación principal sana: 2064 pedidos exportados, cero pendientes/dead en ese momento. `reconcile` devuelve HTTP 500 por `status: attention` desde 11-nov-2026 04:07 UTC; no es un timeout ni un bucle de reintentos. El monitor S10 repitió el mismo incidente en alertas.
- En comparación local de solo lectura: **269 filas con diferencias de contenido**: 253 con celdas comerciales consistentes con hash de exportación pero proyección actual de DB distinta; 14 con celdas comerciales ya diferentes del hash de exportación (origen y actor no probados); 2 con solo columnas técnicas fuera del hash. Además 17 líneas faltantes frente a DB debido a ediciones posteriores a la exportación. Otra ejecución contabilizó 339 frente a 340 del cron; esta diferencia de 1 **no está resuelta** y se requieren capturas consistentes para certificar el total.
- Se observaron diferencias agregadas de 35 unidades y S/1873 entre la hoja y DB; representan visiones distintas, **no automáticamente errores en la hoja**.
- Hash actual: FNV-1a 32 bits de 14 columnas comerciales, layout versión 1. No criptográfico, no cubre columnas técnicas, por lo que no prueba autoría ni manipulación. Las 14 filas alteradas son evidencia de cambio respecto del hash histórico, no evidencia sobre quién o por qué.
- Historial Drive consultable solo cubrió 2 revisiones recientes, ambas de cuenta de servicio; **no** permite atribuir cambios del 11-nov ni las 14 discrepancias a persona alguna.
- Aun si la hoja representa la verdad del reporte, eso **no** equivale a validar automáticamente importes, cantidades vacías, claves o referencias alteradas. Se requiere revisión de negocio y auditoría.

## Problema funcional

`reconcile` trata diferencias entre hoja y proyección actual PostgreSQL como incidentes; el exportador es append-only y los pedidos pueden modificarse después, mientras el cliente también edita el reporte. Por tanto el estado `attention` no discrimina cambios autorizados, divergencias informativas y anomalías estructurales. El error no es responsable material de la CPU: ~7.5 s de tiempo transcurrido cada 30 min.

## Opciones y decisión provisional

1. **No** desactivar globalmente `altered_rows`, silenciar S10 o forzar HTTP 200 sobre cualquier discrepancia: ocultaría errores auténticos.
2. **No** hacer resync masivo desde DB, ni volver a exportar toda la hoja, ni reescribir las 14 filas. Preservar la intención del cliente y la evidencia.
3. Diseñar en QA reconciliación basada en política de columnas y aprobación: `approved_sheet_override` (ajuste autorizado), `stale_db_projection` (DB cambió sin que ello obligue a cambiar el reporte), `unapproved_sheet_change`, `structural_error` (claves duplicadas, referencias rotas, líneas perdidas cuando deban existir, cantidades obligatorias sin valor). Distinguir aviso informativo/advertencia/atención real.
4. Proponer una **línea base aprobada y auditable** de las diferencias existentes, que no altere celdas, preserve estado anterior y detecte cambios nuevos. No aceptar las 14 filas ni celdas obligatorias vacías sin validación.
5. Definir con cliente qué columnas son editables en Sheets, cómo se confirman ajustes y qué significa ausencia de una línea. Mantener versión/autor/fecha y evitar datos sensibles en logs.
6. Evaluar proteger solo las áreas estructurales y permitir áreas de trabajo, sin revocar acceso hasta acuerdo con cliente.

## Criterios de aceptación y QA

- Con datos sintéticos, demostrar que editar un campo autorizado no cambia pedidos operativos ni produce alerta crítica; que una edición no aprobada sí se detecta.
- Pedidos editados en WACRM después de exportarse no deben sobreescribir ajustes del reporte ni disparar una alerta de integridad engañosa.
- Duplicados, claves faltantes, celda obligatoria vacía y escrituras parciales deben seguir alertando.
- Contrato HTTP del cron y del monitor documentado; HTTP 500 únicamente para una condición de atención real, sin ocultar errores de red.
- Reintentos/idempotencia y concurrencia con exportación cada 2 min; no duplicar líneas ni perder ajustes.
- QA aislado antes de cualquier cambio; sin hoja ni DB productivas. PR y aprobación independientes para desplegar.
- **NO-GO para correcciones de datos, borrados o despliegues actuales.** Esta documentación no modifica ni programa cambios.

## Preguntas funcionales pendientes

- ¿Qué columnas puede editar el cliente y con qué alcance?
- ¿La hoja es reporte de situación actual o registro histórico de operaciones?
- ¿Qué diferencia requiere aprobación explícita y quién la da?
- ¿Cómo se representan revisiones, faltantes y ajustes de importes sin afectar el sistema operativo?
