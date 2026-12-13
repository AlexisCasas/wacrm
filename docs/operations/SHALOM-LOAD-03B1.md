# SHALOM-LOAD-03B1 — cercos de entrada para pedidos cerrados

Base: PR #347 (03A PASS, 11/11 workflows), apilado sin fusionar. La regla existente SHALOM-LOAD-01 detiene envíos al cerrar y el cron excluye cerrados. En el código, registro manual y clasificación de voucher no tenían una verificación explícita del cierre administrativo: un pedido cerrado sin shipment podía adquirirlo posteriormente.

- Registro manual, corrección y refresco: mantienen las verificaciones de actor/cuenta/rol y adquieren el mismo lock de shipment que el trigger de cierre, rechazan con motivo existente stopped si ya hay cierre.
- Clasificación de voucher (incluida reconciliación): retorna finalized para el cerrado, antes de crear o corregir una guía; conserva reglas para los demás pedidos. El autorregistro ya invoca la clasificación dentro del lock.
- Trigger BEFORE INSERT como defensa adicional: ningún escritor directo crea shipment para un pedido cerrado. No se cambian grants existentes ni se concede ejecución pública; trigger propietario postgres, sin ejecución API.
- Carrera: si el registro gana el lock, el cierre posterior detiene la guía en su misma transacción; si gana el cierre, la creación se rechaza. QA incluye solicitudes HTTP concurrentes y casos de cierre sin shipment y fila inconsistente antigua.
- No se borran ni actualizan filas existentes, no se reabren cierres, no se envían mensajes ni se cambia pago o entrega. No modifica el circuito ni el criterio 03A.
- Migración nueva con checksum y rollback independiente (restaura cuerpos previos, conserva datos, trigger de cierre y filtro cron). No está aplicada en producción.

Pendiente 03B2: persistencia del código seguro del proveedor y medición de atraso, con prueba de respuesta en vuelo y revisión de contrato. No es válido declarar 03B completo ni un despliegue antes de CI.
