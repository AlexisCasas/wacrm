# OLVA-INT-02 — Compatibilidad Shalom y migraciones

Base de trabajo `06cfcb55`, cierre de [OLVA-INT-01](OLVA-INT-01-INTEGRATION.md) en el [PR #239](https://github.com/AlexisCasas/wacrm/pull/239). Conserva `0ceb5303` (base productiva auditada) y `1f813223` (Olva) como ancestros. El alcance es O01/O02 y la auditoría de las 17 migraciones recibidas.

## Hallazgos y corrección

| Hallazgo | Reproducción en PostgreSQL 17.11 | Corrección en `20261222000017` |
| --- | --- | --- |
| O01 | Validar un voucher de un pedido manual con H1 encendido falló con `23514` (`manual_tracking_disallows_shalom_shipment`) y revirtió la validación. | H1 clasifica el pedido explícitamente manual como `manual_tracking`. La validación termina normalmente, el pedido se excluye del registro automático y de la aplicación de la reconciliación Shalom, y su voucher no reserva un número de guía Shalom. El modo ausente y el modo explícito `shalom` conservan la automatización. |
| O02 | En un pedido listo para despacho, la reconciliación retuvo logística y esperó el bloqueo de envío. El registro explícito retuvo el bloqueo de envío y esperó logística dentro del trigger. PostgreSQL devolvió `40P01`. | La selección de modo comparte el bloqueo de envío con ambos registros. El trigger de inserción toma pagos y envío antes de las verificaciones de cancelación y guía. El registro explícito toma pagos antes de envío. El orden para las rutas que necesitan todos los bloqueos es logística → pagos → envío → guía. |

El trigger sigue rechazando escrituras Shalom en pedidos manuales y las funciones conservan propietario, ACL, firma y `SECURITY DEFINER`. El resultado `manual_tracking` aparece en los conteos de reconciliación en simulación y aplicación, sin crear eventos Shalom. Para pedidos Shalom se mantienen la detección de duplicados de guía, las guardas de cancelación y entrega, y las reglas de suspensión y reactivación de H1. H2/H3, el índice 1B y la búsqueda Inbox quedan fuera del parche.

## Inventario auditado

Los sufijos de la tabla corresponden al prefijo `2026122200`. Los 17 archivos y sus SHA-256 originales se conservan en el [manifiesto](../../../supabase/release/other-carriers-migration-manifest.json), junto al parche `20261222000017`. Se preservan los 148 archivos anteriores y sus versiones. El árbol integrado pasa de 165 a 166 migraciones, sin versiones duplicadas.

| Sufijo | Revisión e implicación para la integración |
| --- | --- |
| `0000` | Crea modos y auditoría. La ausencia de fila conserva Shalom. Las lecturas usan RLS según cuenta y el RPC de configuración exige actor de logística o supervisión. El parche añade el cerrojo de envío a ese RPC. |
| `0001` | Instala la guarda de inserción Shalom. Contiene la inversión logística/envío que corrige el parche, manteniendo el rechazo SQL para modo manual. |
| `0002` | Crea metadatos privados de documentos manuales y el RPC de registro. Separa el archivo manual del documento de voucher H1. |
| `0003` | Crea embalaje manual y congela el modo una vez iniciado. El RPC exige el modo manual y referencia un documento propio del pedido. |
| `0004` | Crea el registro de envíos de plantilla de embalaje, con claves de idempotencia y un único intento abierto por pedido. No usa el registro de envíos Shalom. |
| `0005` | Añade iniciar envío, confirmar resultado y resolver incidencias. El paso a procesado depende del envío confirmado y de sus referencias de auditoría. |
| `0006` | Reemplaza el RPC de reclamo de `0004`. Permite repetir una solicitud ya procesada sin abrir otro envío. |
| `0007` | Añade finalización, reapertura y su auditoría. La reapertura exige supervisor y motivo. La rutina efectiva se revisa también en `0016`. |
| `0008` | Añade consulta paginada de pendientes manuales mediante RPC de lectura. La integración de la vista pertenece a INT-03. |
| `0009` | Crea el registro de envíos de recibos manuales y sus transiciones. Los índices impiden dos intentos abiertos y más de un envío confirmado por pedido. |
| `0010` | Resuelve recibos inciertos con auditoría y sin reenvío automático. |
| `0011` | Marca envíos interrumpidos para revisión. Solo aplica a envíos que quedaron en curso fuera de la ventana prevista. |
| `0012` | Cancela reclamos abandonados antes del envío y conserva la pista de auditoría. |
| `0013` | Añade claves foráneas compuestas de embalaje y recibos a documentos propios de la cuenta y del pedido. Valida las referencias al aplicar. |
| `0014` | Refuerza la pertenencia de cada evento de recibo a su cuenta, pedido e intento en las tablas de resolución, interrupción y cancelación. Valida las referencias al aplicar. |
| `0015` | Reemplaza la resolución de embalaje para exigir evidencia de un envío que efectivamente entró a la fase de envío. |
| `0016` | Consolida la transición efectiva `processed → finalized` y reapertura supervisada. Las etapas manuales y su exposición se revisan en INT-03. |

Las claves de `0013` y `0014` se verificaron en el replay sintético. Si en el preflight el VPS registra alguna de las migraciones Olva anteriores a estas restricciones, corresponde revisar las referencias ya existentes antes de ejecutar el tramo pendiente.

## Evidencia y límites

- Prueba local sobre PostgreSQL 17.11 con esquemas mínimos de Auth y Storage y pgvector disponible. Se aplicaron las 165 migraciones de INT-01, se reprodujeron O01 y O02 y se aplicó el parche 166 en la misma base sintética. Pasaron los cinco grupos nuevos, el flujo SQL de Olva, las comprobaciones de esquema y privilegios, las 85 aserciones H1 (incluida la pausa y reanudación) y las 194 de logística Shalom. También pasaron la reversión y reinstalación de H1, seguidas de la reaplicación del parche y la repetición de las pruebas.
- El workflow de INT-02 arranca una base Supabase descartable con las 148 migraciones de la base, contrasta el ledger, aplica las 18 del bloque Olva y verifica el ledger final. Ejecuta el flujo manual y las pruebas de H1 con sesiones paralelas. El workflow general cubre también la reconstrucción desde cero y reaplica el parche tras su prueba de rollback y reinstalación de H1.
- La prueba de preservación conserva como referencia el árbol de cierre de INT-01 y compara sus migraciones con la rama activa. Esto mantiene verificables los 165 archivos congelados mientras se agregan incrementos.
- Estado de producción: NO-GO. El trabajo de interfaz, flags y estados manuales corresponde a INT-03. El CI integral, el artefacto y el despliegue corresponden a sus incrementos aprobados. Para el futuro preflight se requiere contrastar el ledger del VPS y verificar el índice 1B por separado.
