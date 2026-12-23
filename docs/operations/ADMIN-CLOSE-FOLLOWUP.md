# Finalizado administrativamente: reanudar automatizaciones y enviar “Ofertas Herramientas”

Migración `20270222000000_admin_close_followup.sql`. **Apagado por defecto** en cada cuenta; activar y pausar están en la cabecera de la migración.

## Qué hace
Solo en la transición (cuando se crea el cierre del pedido):
1. Quita la pausa de automatizaciones que puso la confirmación del pedido (igual que el botón “Reanudar”).
2. Deja un envío en cola por pedido e intenta enviar en el momento el flow activo llamado exactamente `Ofertas Herramientas`.

Los cierres anteriores no generan cola. Cancelaciones, entregas y otros finales no cambian.

## Decisiones tomadas (revisar antes de activar)
- **“Reanudar desde el siguiente paso”**: las ejecuciones que la confirmación del pedido terminó no se reviven. El sistema las cierra de forma definitiva y
  las esperas de automatizaciones se marcan `done` sin motivo, así que no hay datos para saber cuál era el siguiente paso sin arriesgar repetir mensajes.
  Lo que vuelve a funcionar son los disparadores nuevos (palabras clave, IA, automatizaciones).
- **Seguimiento Shalom**: sigue deteniéndose al finalizar (regla SHALOM-LOAD-01). No se reanuda.
- Con **pausa manual** del vendedor o **otro pedido abierto** del contacto: no se reanuda ni se envía.
- **Ventana de 24 h de WhatsApp**: si está cerrada no se envía y no se reintenta solo; se reintenta con el botón cuando el cliente escriba.
- Dos pedidos del mismo contacto reciben un envío cada uno.

## Soporte
El panel del pedido muestra el estado y, si es `failed`, el botón **Reintentar envío**.

| estado | significado |
|---|---|
| `pending` | en cola; la cron `/api/flows/waits/cron` reintenta durante 24 h (máx. 5 intentos) |
| `sent` | Meta aceptó al menos un mensaje del flow; no se repite, aunque un paso posterior falle |
| `failed` | no se envió; ver `reason`; recuperable con el botón |
| `uncertain` | pudo haber salido; nunca se reenvía; revisar el chat |

```sql
SELECT order_id, status, reason, attempts, updated_at FROM order_admin_close_followups WHERE status <> 'sent' ORDER BY updated_at DESC;
```

Límite conocido: `sent` significa que Meta aceptó el mensaje. Un fallo de entrega informado después por webhook queda en el mensaje, no en esta cola.
