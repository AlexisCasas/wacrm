# FIN-FIX-01 / SHALOM-LOAD-02 — resumen anonimizado (2026-12-13, Lima)

Fuente: resumen de las auditorías de solo lectura ejecutadas por el operador en la VPS y compartidas en la conversación de trabajo. Los tres informes originales permanecen locales; este documento no pretende sustituirlos ni constituye una nueva consulta de producción.

## FIN-FIX-01 — PASS (diagnóstico, no corrección)
- Cinco casos reportados: voucher validado, packing, partially_paid (un pago), exclusión de lista, not_found/requires_attention, sin próxima consulta, cierre, cancelación, entrega o reemplazo. Sin otros pedidos en la conversación.
- El GET habilita el botón sin comprobar exclusión ni entrega; la RPC instalada retorna order_excluded y el POST responde 409. El diseño original de exclusión es solo visual.
- 327 excluidos; 33 cumplen las demás condiciones de cierre (18 activos, 9 en atención, 6 sin envío; 32 saldo pendiente, 1 pagado). El resumen también reporta 136 de 445 botones habilitados que fallarían (82 exclusión, 54 entrega); son universos de medición distintos cuya diferencia exacta no está desglosada en el resumen.
- SHALOM-LOAD-01 operativo: 337 cierres sin seguimiento activo, próxima consulta ni claim; 35 cierres posteriores al despliegue detenidos por trigger. Sin nuevas consultas tras parada ni avisos/alertas nuevos; historial conservado. Autorregistro y resultado en vuelo verificados por código, no por prueba productiva.

## SHALOM-LOAD-02 — PASS (diagnóstico)
- 46 guías con 404: 42 fuera de cola, 4 aún activas (<24h). 37 previamente reconocidas que pasaron a 404, todas at_origin. No se conoce si se eliminaron, anularon, depuraron o estaban temporalmente indisponibles.
- Límite interno 120/h, utilización media 57%, atraso máximo 18 min. Ahorro simulado 0,7%, techo teórico 2,9%; degraded_order (6%) se recuperó en la muestra, no suspender por este error. Sin causalidad demostrada sobre carga VPS o recargas Inbox.
- Propuesta provisional (SHALOM-LOAD-03, fuera del PR): not_found consecutivo >=8 y >=12h sin éxito; conservar el tope de 24h, sin suspender por degradación técnica, 429, credenciales, timeout o JSON inválido. Dos recuperaciones con umbrales inferiores; solo 17 días observados. Solicitar semántica al proveedor.
- Limitaciones: sin tabla de registro de migraciones; inferencia por objetos instalados; 409 no registrados en logs; total financiero no reconstruido en cuatro casos.

## FIN-FIX-02 — candidato
Permitir cierre administrativo de pedidos excluidos sin quitar su exclusión. La elegibilidad SQL compartida entre GET y POST conserva autorización, voucher validado, bloqueo por cancelación o entrega, idempotencia y reglas de routing existentes (incluida la exclusión de otros pedidos de la lista al decidir routing; no se amplía en este PR). El POST revalida bajo el lock existente. Los pedidos excluidos siguen ocultos de Pedidos confirmados; su estado individual puede ser Finalizado. No se registra pago, devolución, entrega ni mensaje; el saldo se conserva. No se modifica SHALOM-LOAD-01; su trigger detiene seguimiento y conserva historia al insertar el cierre.

Despliegue posterior: verificar base real, permisos, versión y checksum, aplicar exclusivamente la nueva migración antes de publicar imagen compatible; no backfill ni cierre masivo. Rollback de aplicación: imagen anterior compatible con RPC nueva; restaurar función previa si se requiere reversión funcional bajo autorización, sin eliminar cierres ya registrados. No ejecutar en producción en este PR.

Gates: replay de migraciones, manifest, QA real local con datos sintéticos, navegador y regresión de permisos, cancelación, entrega, exclusión y tracking. No declarar PASS hasta CI. Pendientes independientes: SHALOM-LOAD-03, INBOX-STAB-01/02.

## CI-01 — corrección de los tres fallos del primer candidato
- Preservación F3: registro exacto de las cinco modificaciones autorizadas; el verificador sigue activo y se comprobó que los blobs de origen coinciden con la revisión de preservación.
- Rollback F3: excluir únicamente la migración FIN-FIX-02, fuera del alcance de F3, igual que FIN-08 y SHALOM-LOAD-01. Prueba de rollback independiente en QA desechable.
- Elegibilidad: las dos funciones internas de autorización revocan EXECUTE incluso a service_role. La función de lectura necesita el mismo límite de seguridad que el RPC de cierre: SECURITY DEFINER, propietario postgres, search_path fijado, solo EXECUTE a service_role y validación de actor/cuenta/pedido antes de devolver datos. No se concede acceso a las funciones internas ni al navegador.
- Repetir CI antes de aceptar. Ninguna migración se ha aplicado en producción.
