# SHALOM-FIX-A: fechas de llegada, cuota observable, orden no disponible e intervalo de origen

Sin migraciones. Desplegar requiere autorización aparte.

## Cambios de código

| # | Antes | Después |
|---|---|---|
| A1 | `status.destino.fecha` sin zona se leía como UTC en el contenedor | Se lee como hora de Perú (`-05:00`). Con zona explícita no cambia. Otras formas sin zona se descartan (`destination_entered_source='observed'`) |
| A2 | `Retry-After` y la cuota no se registraban | La línea `[shalom] provider outcome` incluye `retryAfterSeconds` y `rateLimit` (solo enteros). Se escribe en toda respuesta no exitosa, y en una exitosa si trae `Retry-After` o queda 1/4 de la cuota o menos |
| A3 | `degraded_order` podía llevar a `requires_attention` | Solo se reintenta con backoff. `not_found` e `invalid_identifier` no cambian |

Que las fechas sin zona son de Perú se dedujo de dos respuestas reales (2026-12-04); falta que el operador del servicio lo confirme.
El significado de `x-ratelimit-*` no está documentado por el proveedor.

## A4: configuración (se aplica al desplegar, no está en el código)

En `.env.local`, y recrear la aplicación:

```
SHALOM_CONFIG_JSON='{"timeoutMs":15000,"batchSize":10,"leaseSeconds":600,"tickMinutes":5,"intervalMinutes":{"at_origin":360}}'
```

Comprobar antes que los demás valores sigan siendo los vigentes. «En origen» y las guías sin estado pasan a consultarse cada 6 h; «En tránsito» sigue en 3 h
y «En destino» en 12 h. Las consultas ya programadas conservan su hora. Reversión: restaurar la línea anterior y recrear.

## Reparación de llegadas guardadas antes de este cambio

Listado de solo lectura:

```sql
SELECT order_id, destination_entered_at, status_changed_at, last_raw ->> 'destino_fecha' AS fecha_cruda,
       LEAST((last_raw ->> 'destino_fecha')::timestamp AT TIME ZONE 'America/Lima', status_changed_at) AS propuesta
  FROM public.order_shipments
 WHERE destination_entered_source = 'shalom'
   AND last_raw ->> 'destino_fecha' ~ '^\d{4}-\d{2}-\d{2}([ T]\d{2}:\d{2}(:\d{2}(\.\d+)?)?)?$';
```

- Revisar fila por fila: `last_raw` se sobrescribe en cada consulta y debe seguir mostrando la llegada. No reparar filas ya corregidas por el código nuevo.
- La corrección es una escritura en producción: necesita autorización, identificadores acotados y los valores anteriores guardados.

## Avisos a clientes

Con el aviso de la cuenta activado y plantilla de llegada, cada llegada crea un aviso `pending`. No sale mientras `SHALOM_CUSTOMER_MESSAGES_ENABLED` no sea
`true`, y no caduca: antes de activar ese interruptor hay que revisar y resolver los pendientes.
