# Etiquetas «Ofertar» y «Abandono»

WACRM pone y quita solo dos etiquetas de contacto según los días desde la llegada del pedido a destino (día 0 = primera llegada de la guía actual, calendario de Lima):

| Días | Etiqueta |
| --- | --- |
| 0–19 | ninguna |
| 20–29 | Ofertar |
| 30 o más | Abandono (reemplaza a Ofertar en ese pedido) |

- Solo pedidos que siguen en destino, con fecha de llegada confiable y una consulta correcta a Shalom desde el día del corte.
- Un contacto con varios pedidos lleva la unión de sus etiquetas.
- Se quitan al entregar, cancelar, cerrar, resolver o devolver el caso, o corregir la guía.
- Nadie las puede poner, quitar ni borrar a mano (tampoco flujos, automatizaciones ni la API).
- No envían mensajes, no disparan «etiqueta añadida», no cambian visibilidad ni asignación. Olva y otras agencias quedan fuera.
- Se actualizan en el ciclo de Shalom (cada 5 minutos). Están apagadas hasta activarlas por cuenta.

## Activación (requiere autorización)

Orden: aplicar `supabase/migrations/20270219000000_pickup_age_tags.sql`, desplegar la imagen, contar y encender.

```sql
-- 1. Cuántos pedidos se etiquetarían (no escribe nada)
select public.reconcile_pickup_age_tags('<account_id>', now(), true);
-- 2. Encender
insert into public.pickup_age_tag_settings (account_id, enabled) values ('<account_id>', true)
on conflict (account_id) do update set enabled = true, updated_at = now();
```

## Apagar y revertir

```sql
-- Apagar: en el siguiente ciclo se retiran todas las etiquetas puestas
update public.pickup_age_tag_settings set enabled = false, updated_at = now() where account_id = '<account_id>';
```

Para revertir del todo: volver primero a la imagen anterior y después ejecutar `supabase/rollback/20270219000000_pickup_age_tags_rollback.sql` (borra las dos etiquetas de sistema y su historial).
