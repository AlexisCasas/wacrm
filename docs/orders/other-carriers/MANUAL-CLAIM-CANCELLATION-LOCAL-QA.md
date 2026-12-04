# WACRM — Otras agencias — cancelación de reservas anteriores al envío

**Estado:** código publicado en rama aislada. No existe QA local, SQL aplicado, UI ni despliegue.

## Comportamiento
Una reserva de boleta que permanece en `claimed` más de cinco minutos puede ser cancelada por logística/supervisor mediante una acción humana explícita. Se guarda actor, fecha y motivo. El estado pasa a `failed` con código `abandoned_claim`. No hay llamada a WhatsApp, no se envía nada, no se modifica el pedido y nunca hay reenvío automático.

Una reserva `sending` **NO puede cancelarse así**: podría haberse enviado y debe pasar al proceso de revisión `uncertain`. Cancelar `claimed` no demuestra que el proveedor no recibió nada, pero el propio flujo requiere `sending` antes de intentar llamar al proveedor.

## Pruebas de QA LOCAL obligatorias
- [ ] Flags ausentes -> HTTP 403, sin SQL.
- [ ] `claimed` reciente -> 409 `not_stale`.
- [ ] `claimed` antiguo -> `failed`, código correcto, un solo registro de auditoría.
- [ ] Misma cancelación otra vez -> idempotencia, sin eventos nuevos.
- [ ] `sending`, `uncertain`, `sent`, `failed` -> no se cancelan.
- [ ] Concurrencia real PostgreSQL: marcar `sending` vs. cancelar, ningún estado imposible, sin deadlocks.
- [ ] Rol comercial, viewer y otra cuenta -> acceso denegado.
- [ ] Documento de otra orden o cuenta -> denegado.
- [ ] Validar reintento posterior con el mismo request_key solo tras cancelación exitosa; nunca reenviar automáticamente.
- [ ] Verificar ausencia de cambios en Shalom, vouchers, OCR, pagos, plantillas y conversaciones.
- [ ] Aplicar migraciones en orden sobre PostgreSQL/Supabase locales con datos ficticios y sin salida de red real.
- [ ] Realizar typecheck, lint, unit tests, pruebas RLS, integridad referencial y rollback antes de GO.

## Bloqueos generales
Aún falta integrar UI, corregir posibles fallos SQL/TypeScript, resolver el formato de las plantillas con encabezados multimedia y ejecutar el QA local integral. La rama está alejada de los cambios recientes de producción; revisar compatibilidad antes de integrar.

**No autoriza producción ni activación de flags.** La condición funcional sigue siendo Shalom predeterminado y sin modificaciones.
