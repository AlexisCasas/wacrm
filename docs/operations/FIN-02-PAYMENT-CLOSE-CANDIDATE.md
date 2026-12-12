# FIN-02 — Candidate de pago y cierre atómico (QA aislado)

Base FIN-01: c3365f1e; producción auditada be310dbe. Este incremento es candidato de desarrollo, NO migración de release ni activación. El SQL se aplica solamente a Supabase loopback desechable en el workflow FIN-02. Las rutas y el botón productivos no cambian. No usar en VPS.

- FIN-02A: snapshot de saldo exacto desde ledger confirmado y versión financiera; validar proyección, voucher, rol y bloqueos. No inferir moneda de cuenta; el modelo actual solo admite PEN.
- FIN-02B: registrar/confirmar saldo mediante RPC existentes; source formal_close, actor y eventos nativos. Requiere fecha declarada de cobro si se registra saldo (no se inventa paid_at). Fecha histórica desconocida sigue pendiente FIN-07.
- FIN-02C: una transacción para pago, cierre, routing y recibo idempotente. Rechazo posterior a escritura genera excepción y rollback. La prueba de fallo inyectado comprueba rollback después de ejecutar el cierre.
- FIN-02D: bloqueo financiero/logístico/shipment, comparación de snapshot, recibo por pedido y clave por cuenta, replay con fingerprint. Todavía falta demostrar inventario completo de locks y carreras con workers, corrección/cancelación y multipedido antes de integración; no habilitar.
- FIN-02E: source, actor, notas, eventos financieros, recibo con resultado; no inventar método, operación o evidencia.
- Mantiene el bloqueo existente de entregados hasta ratificar la propuesta de FIN-01. No procesa cierres históricos.
- FIN-03/04/06 pendientes: detener tracking, fencing, exclusiones, reapertura/refinalización. El candidato NO implementa esos efectos. No conectar a UI ni desplegar aisladamente.
- La migración final se generará con Supabase CLI en entorno compatible y se ubicará después de la última versión existente, con manifest/ledger actualizados y QA de integración. No agregar SQL candidato al ledger hasta entonces. La fecha desconocida, compatibilidad de rollback y tratamiento de correcciones posteriores son gates explícitos.
- Los tests de QA se habilitan únicamente con FIN02_CANDIDATE_QA=true y LOCAL_URL loopback; el resto de CI no instala el candidato. No datos reales, secretos de producción, proveedor ni WhatsApp.
