# Vendedores por campaña de Meta

Cada campaña de Meta puede tener un vendedor. El chat que llega desde un anuncio de esa campaña queda asignado a esa persona. El flow sigue atendiendo el producto.

## Reglas

- Vendedor elegible: miembro de la cuenta, rol `owner`/`admin`/`agent`, área `commercial` o `supervisor`. Logística nunca.
- Se asigna solo un chat sin responsable y que no esté en la etapa `logistics`. La primera asignación se conserva.
- Si el chat no tiene responsable y vuelve a entrar por un anuncio, se asigna.
- No es retroactivo. Única espera: si el anuncio aún no está en el catálogo sincronizado, el cron de Meta Ads reintenta (hasta 48 h), y solo si el vendedor ya estaba configurado cuando llegó el lead.
- La asignación automática no notifica; la manual sí.
- Visibilidad de chats: sin cambios. Logística no ve etiqueta, filtro ni selector de responsable.
- Configuran: owner, admin o supervisor (`/campaign-sellers`).

## Cambio en la asignación manual

Con logística activa, un usuario solo puede asignar a un vendedor elegible. Sin logística activa, a cualquier miembro. Automations, traspaso de IA y flows (servidor) no cambian.

## Límites conocidos

- Requiere Meta Ads sincronizado en la cuenta.
- Con los filtros Estado/Cobranza activos, «Sin asignar» excluye la etapa logística en el navegador, no en la consulta.
- Retirar a un miembro o cambiarle el área no limpia sus chats ni sus campañas; las nuevas asignaciones se omiten hasta elegir otro vendedor.

## Despliegue

1. Aplicar `supabase/migrations/20270220000000_campaign_seller_assignment.sql` (antes de la imagen). El índice sobre `conversations` se crea sin `CONCURRENTLY`; tiene `lock_timeout` de 5 s.
2. Desplegar la imagen.
3. Configurar vendedores. Sin configuración no se asigna nada.

La política `conversations_select` de producción difiere de la de `main` (línea CPU-01/02); esta migración no toca políticas.

Rollback: volver a la imagen anterior y ejecutar `supabase/rollback/20270220000000_campaign_seller_assignment_rollback.sql`.
