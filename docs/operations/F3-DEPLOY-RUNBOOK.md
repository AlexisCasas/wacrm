# Fase 3: despliegue preparado (NO ejecutado), sin respaldos nuevos

Requiere aprobación explícita del dueño. Prohibido crear dumps, copias de archivos o snapshots.

## 1. Qué se entrega

- SHA: el HEAD de `integ/f3-prod-line-20261208` aprobado; la imagen es el artefacto «F3 candidate artifact» **de ese SHA** (verificar `SHA256SUMS`).
- Línea productiva de partida: `supabase/release/f3-production-line.txt` = `f55601fb` (imagen `wacrm-app:shalom-vr-ocr-f55601fbeef2`, IMAGE ID `56c16482750b…`, desplegada 2026-12-09 05:22Z; antes `954abdaa`; las
  migraciones `20270115000000`–`20270115000010` de Shalom-VR ya están aplicadas). Si producción cambió, parar e integrar de nuevo.

## 2. Qué NO queda apagado al migrar

- Siete funciones existentes pasan a rechazar operaciones sobre pedidos anulados (entrega manual, envíos de plantilla, revisión y asociación de voucher).
- Un disparador nuevo en `order_shipments` registra la llegada a destino (si falla, no interrumpe el seguimiento) y carga las llegadas ya conocidas en una tabla nueva.
- `notifications` admite un tipo de aviso adicional.

Todo lo demás depende de interruptores por cuenta, apagados y sin fila.

## 3. Comprobaciones previas (parar ante cualquier fallo)

1. CI sin fallos en el SHA; artefacto verificado.
2. Imagen productiva igual a la línea de partida; carga y disco con margen; horario de baja actividad.
3. `supabase/release/f3-preflight.sql` contra producción (transacción de solo lectura; requiere autorización de acceso).
4. Ninguna de estas variables definida: `F3_PICKUP_NOTICES_RUNNER_ENABLED`, `F3_PICKUP_NOTICES_SEND_ENABLED`, `LOGISTICS_POLICY_RUNNER_ENABLED`,
   `RECOVERY_CANDIDATES_DISMISS_ENABLED`. No se instala ningún cron nuevo.
5. Contenedor anterior identificado y conservado.

## 4. Orden

Primero la base (la imagen vigente sigue atendiendo), después la aplicación. Nunca la imagen nueva sobre la base sin migrar.

Las 25 migraciones, en orden de versión entre ellas (todas anteceden en número a las `20270115*` ya aplicadas; producción no tiene libro de migraciones, se aplica archivo por archivo con `psql`, **nunca** `db push`), una transacción por archivo (`psql -1 -v ON_ERROR_STOP=1`), registrando cada versión como hace el proyecto:
`20261208000000` … `20261218000000` (13) y `20270101000000` … `20270112000000` (12). Excepción: `20261210000001` crea índices `CONCURRENTLY`
sin transacción; seguir `F3-CONCURRENT-INDEXES-PROCEDURE.md`. Usar `lock_timeout = '5s'` y reintentar fuera de hora punta si no obtiene el bloqueo.

Después: cambiar la imagen conservando red y alias `wacrm-app`.

## 5. Pruebas de humo

Salud y acceso; Inbox carga y entra un mensaje real sin provocarlo; filtro «Pago pendiente»; Pedidos confirmados; una corrida del cron de Shalom sin
error; pantalla de Olva; un Flow en curso avanza (FLOW-01); las pantallas de Fase 3 responden «no habilitado». No enviar nada a Meta para probar.

## 6. Observación (primeras 24 h)

Errores 5xx del webhook y de la app, fallos de los crons, filas en `order_shipment_arrival_capture_failures`, CPU de la base, rechazos nuevos al
anular, entregar o asociar vouchers.

## 7. Interrupción y recuperación

| Momento | Acción |
|---|---|
| Falla el preflight | No se toca nada |
| Falla una migración | Esa se revierte sola. Parar. Las anteriores quedan; si molestan, `psql -1 -f supabase/release/f3-rollback.sql` |
| Falla la aplicación | Volver al contenedor anterior (la base migrada se conserva) |
| Falla el comportamiento de la base | Imagen anterior **y** `f3-rollback.sql` |
| Falla una función de Fase 3 encendida | Apagar su interruptor |

`f3-rollback.sql` restaura definiciones; **no recupera datos**. No deshace anulaciones ejecutadas, registros hechos por personas ni envíos.

## 8. Riesgo residual sin respaldos (bloquea el GO mientras no se acepte)

- El servidor no tiene archivado de WAL ni respaldo programado de la base (revisión de solo lectura del 09/12/2026).
- El último volcado hallado es del 30/11 y su copia de archivos está incompleta. Restaurarlo perdería todo lo posterior.
- Ante pérdida o corrupción de datos (por el despliegue, un error humano o el disco) **no hay recuperación verificable**.
- No demostrado: la imagen anterior atendiendo usuarios sobre la base migrada; tiempos de las migraciones con el volumen real.

## 9. Activación gradual (una cuenta piloto, de una en una)

1. Incidencias y simulación de reglas (sin crear nada). 2. Reglas AUD con criterio aprobado. 3. Bandeja de no recogidos. 4. Solicitudes de
cancelación tardía. 5. Retornos y productos recuperados. 6. Registro de devoluciones y decisiones de adelanto. Cada paso con visto bueno antes del
siguiente. **Permanecen apagados:** ejecución de anulaciones, envíos a clientes, aviso al asesor, venta de recuperados y detección sin fuente.

## 10. Aprobaciones pendientes

Matriz de `F3-DECISIONS-STATUS-20261209.md`; acceso de solo lectura para el preflight; QA aislado con usuarios; aceptación expresa del riesgo del punto 8;
y la orden de desplegar.
