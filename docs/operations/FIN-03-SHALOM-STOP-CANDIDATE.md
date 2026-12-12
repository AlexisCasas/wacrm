# FIN-03 — Detención Shalom, candidato integrado

Base: FIN-02 PR #330 ed0cc887 (7 checks sustantivos PASS). Este cambio NO es migración de release ni modificación productiva.

- FIN-03A/B: trigger de efectos al insertar recibo V2 dentro de la transacción FIN-02; detiene active/requires_attention, conserva último estado/guía, invalida próxima consulta/token/lease, registra tracking_stopped, resuelve alertas Shalom aplicables. Sin shipment no crea nada; conserva stopped ajeno y delivered.
- FIN-03C: filtro de claim, clasificación de autorregistro y guard de INSERT/UPDATE para impedir nuevas guías, refresh y reactivación. Scope: cierres nuevos V2; legado se trata en FIN-07. Reapertura reemplazará predicado de recibo por generación vigente en FIN-06.
- FIN-03D: suprime mensajes de llegada/15d y voucher pendientes; excluye avisos pickup no enviados y filtra claims/evaluación pickup. Mantiene sent/uncertain y el resultado honesto de un envío en curso. No modifica mensajes comerciales ni dispara Meta.
- FIN-03E: claims antiguos pierden token, apply_shipment_poll ignora stopped y release no reprograma. RPC fin03_poll_permitted revalida token, versión, lease, estado y cierre. **Pendiente de integrar este RPC inmediatamente antes de queryProvider en poller y verificar contabilidad de reservas del circuito, y guards pre-dispatch de todas las rutas externas** en FIN-08. La prueba verifica permiso falso tras cierre, no demuestra que el worker actual lo consuma. Una llamada ya iniciada no puede deshacerse.
- Ajuste orden de locks FIN-02: logística -> pagos -> shipments según H1. Falta revisar grafo completo, incluida interacción con row locks de dispatch y operaciones multipedido, antes de release. No habilitar candidato parcialmente.
- Candidatos de Fase 3, auditoría no pickup y exclusión general quedan en FIN-04; no confundir este filtro de envío con auditoría completa.
- QA: workflow exclusivo loopback instala FIN-02 y FIN-03, fault injection y pruebas nuevas; no se registra migración de producción. Consolidar en migración aditiva generada con CLI y revisar ledger, RLS/ACL y rollback antes de desplegar. No incluir fault injection en release.
- PR #329 (BSUID avisos) es rama paralela, no fusionada aquí; reconciliar cambios en FIN-08 si se despliega antes.
