# OLVA-INT-03 — Interfaz de otras agencias

Base de este incremento: OLVA-INT-02, PR #240, commit `82639c8`. La interfaz se integra en Confirmados e Inbox y mantiene el flujo de pagos.

## Interfaz y pendientes

- El selector se muestra una sola vez en Envío del detalle de Confirmados. Los cambios siguen sujetos a la autorización de logística y a la validación del servidor.
- La modalidad Shalom implícita o explícita conserva sus secciones. La modalidad manual muestra boletas, embalaje y estado manual. Si la modalidad no se puede verificar, las acciones logísticas quedan bloqueadas y pagos sigue visible.
- La lista «Seguimientos manuales» usa el endpoint paginado `/api/orders/logistics/manual-pending`, que comprueba la cuenta y el rol de logística. El botón Gestionar abre el detalle manual. La lista se actualiza tras cambios logísticos, excluye pedidos finalizados y admite paginación.
- El orden de lectura evita que una respuesta anterior reemplace el estado de una consulta posterior, tanto en Confirmados como en Inbox.

## Estados

El contrato existente permanece en `pending → packing → processed → finalized`. Procesado exige confirmación del envío de embalaje. Se puede finalizar desde Procesado. La reapertura desde Finalizado a Procesado exige supervisor y motivo. Las etapas En tránsito y En destino no forman parte de este contrato manual. Una respuesta desconocida bloquea las acciones y permite reconsultar.

## Activación

Los flags públicos se incorporan durante `next build` y deben suministrarse como build args al construir la imagen. Los flags de servidor se evalúan en ejecución. Todos quedan en `false` por defecto.

| Acción | Flag público | Flag de servidor adicional a `WACRM_MANUAL_CARRIER_WRITE_ENABLED` |
| --- | --- | --- |
| Mostrar módulo | `NEXT_PUBLIC_WACRM_MANUAL_CARRIER_ENABLED` | Las lecturas usan autorización y RLS |
| Configurar modalidad | `NEXT_PUBLIC_WACRM_MANUAL_CARRIER_SELECTOR_ENABLED` | El flag general de escritura |
| Iniciar embalaje | `NEXT_PUBLIC_WACRM_MANUAL_CARRIER_PACKAGING_ENABLED` | `WACRM_MANUAL_CARRIER_PACKAGING_ENABLED` |
| Enviar plantilla de embalaje | `NEXT_PUBLIC_WACRM_MANUAL_CARRIER_SEND_ENABLED`, con embalaje habilitado | `WACRM_MANUAL_CARRIER_PACKAGING_ENABLED` y `WACRM_MANUAL_CARRIER_SEND_ENABLED` |
| Finalizar o reabrir | `NEXT_PUBLIC_WACRM_MANUAL_CARRIER_STATUS_ENABLED` | `WACRM_MANUAL_CARRIER_STATUS_ENABLED` |
| Registrar boleta | `NEXT_PUBLIC_WACRM_MANUAL_CARRIER_RECEIPT_UPLOAD_ENABLED` | `WACRM_MANUAL_CARRIER_RECEIPT_UPLOAD_ENABLED` |
| Enviar boleta | `NEXT_PUBLIC_WACRM_MANUAL_CARRIER_RECEIPT_SEND_ENABLED` | `WACRM_MANUAL_CARRIER_RECEIPT_SEND_ENABLED` |

El módulo y cada acción pública requieren su flag explícito. Las combinaciones anteriores de flags QA siguen disponibles para los escenarios ya existentes. La resolución de envíos inciertos conserva su flag de servidor propio.

## Validación

Las pruebas de OLVA-INT-02 aprobaron el upgrade de migraciones y la regresión H1/H2/H3 en GitHub Actions. INT-03 incorpora pruebas de selección de modalidad, respuesta de error, estados y flags. La validación integral en Supabase temporal, la construcción del artefacto y el despliegue corresponden a los incrementos siguientes.
