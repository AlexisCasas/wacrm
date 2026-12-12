# Plan único de despliegue — Drag & Drop + Borradores de voucher + Cámara directa

**Estado: PLAN. Nada se ha desplegado ni migrado. Requiere aprobación expresa antes de ejecutar cualquier paso.**
Base productiva vigente al preparar este plan: `integ/orders-ui-release-20261201` @ `1719cfd0` (imagen `wacrm-app:orders-ui-1719cfd0`).
Contenido: #216 (Drag & Drop, solo UI) + #214 (borradores: 1 migración aditiva, 3 RPC, 1 ruta, UI) + #218 (cámara directa en el compositor del Inbox: solo UI, sin migración, sin backend). Un solo despliegue = **1 migración + 1 imagen**. La cámara no añade pasos de base de datos ni de rollback propios: vuelve con la imagen anterior.

## 0. Condiciones previas (todas deben cumplirse)
1. Todos los checks de GitHub de la PR de integración en PASS (incluye SQL, carrera, typecheck, lint, tests, build y Playwright con capturas revisadas).
2. Aprobación expresa del responsable (fecha/hora de ventana).
3. Revalidar el estado productivo en la ventana: la imagen en ejecución sigue siendo `orders-ui-1719cfd0` y el commit base no cambió (si cambió, rebasar y repetir CI).
4. Decisión explícita sobre: política de retención de archivos eliminados (hoy NO se borran), sin distinción creador/validador, bloqueo total por embalaje.
5. Compatibilidad con Fase 3: ver sección 6.
6. Carga del host aceptable (el VPS ya sufrió una caída por carga el 2026-11-28): no construir ni correr suites en el VPS; la imagen se construye en CI/runner externo.

## 1. Respaldo (antes de tocar nada)
- Respaldo lógico completo de la base de producción con el procedimiento vigente del proyecto, **y** copia puntual verificable de `order_documents` y `order_logistics_events` (conteos y checksum anotados).
- Registrar: ID/digest de la imagen actual, `docker inspect` del contenedor `wacrm-app-1`, variables de entorno (sin imprimirlas), alias de red/proxy que el contenedor debe conservar (el intento de F3 del 2026-11-15 falló por perder el alias `wacrm-app`).
- Anotar conteos previos: vouchers por estado, `order_logistics` por estado, eventos por tipo (línea base para la verificación posterior).
- Guardar todo en el kit de despliegue (carpeta de kit con fecha, permisos restrictivos, sin datos en el repositorio).

## 2. Orden de ejecución
1. Dejar la imagen nueva ya construida y verificada (digest fijado) **sin arrancarla**.
2. Aplicar `supabase/migrations/20261219000000_order_voucher_drafts.sql` (una transacción). Aditiva; el `ADD CONSTRAINT` revalida `order_documents` (tabla pequeña, bloqueo breve). La app anterior **sigue siendo compatible** con la BD nueva (nunca lee `draft`/`discarded`).
3. Verificar el esquema (sección 4-A) **antes** de cambiar la app.
4. Reemplazar el contenedor de la app conservando red/alias/variables; mantener el contenedor anterior detenido y reservado (“parked”) para rollback inmediato.
5. Verificaciones de salud (sección 4-B).
6. Registrar la migración como aplicada en el ledger del proyecto con su checksum (`supabase/release/migration-manifest.json`).

## 3. Rollback
- **Aplicación (rápido, sin tocar la BD):** detener la imagen nueva y volver a arrancar el contenedor reservado `orders-ui-1719cfd0` con el mismo alias de red. Es seguro con la BD ya migrada.
- **Base de datos (solo si hace falta):** `docs/orders/voucher-drafts/ROLLBACK.sql` en una transacción: mueve los `draft`/`discarded` a `rejected` (historial conservado), remapea los 3 eventos nuevos, reconstruye el CHECK de eventos sin los tipos nuevos, restaura `voucher_shape`/`status_check` y elimina las 4 funciones. El guard `order_documents_guard()` **se deja como está** (sus ramas de borrador quedan inertes porque el CHECK ya no admite esos estados); no hay paso manual de restauración. Los eventos conservan id, fecha, documento y actor, y el tipo original queda en `detail.rolled_back_from`. Comportamiento **probado en CI** con `verify-rollback.sh`. **Nada se borra.**
- Si el SQL de rollback falla o hay duda de integridad: restaurar el respaldo del paso 1 (solo con aprobación expresa).
- Criterio de rollback inmediato: cualquier fallo de la sección 4 o error 5xx sostenido en `/api/orders/logistics/*`.

## 4. Verificaciones
**A. Esquema (solo lectura):** estados `draft`/`discarded` permitidos; los 3 RPC existen y **no** son ejecutables por `anon`/`authenticated`; el vocabulario de eventos conserva todos los tipos previos más 3; conteos de `order_documents` y `order_logistics_events` iguales a la línea base; el guard actualizado existe.
**B. Salud de la app:** contenedor `healthy`; login y `/confirmed-orders` cargan; `GET /api/orders/logistics/documents?order_id=<pedido>` responde 200 a un usuario de logística y 403 a uno comercial; sin errores nuevos en los logs de la app y del gateway durante 15 minutos; webhook de WhatsApp y flujos comerciales sin cambios (conteos de entrega estables); carga del host normal.
**C. Funcional controlada (con aprobación, un pedido de prueba designado por el responsable):** guardar borrador → recargar → enviar a revisión → validar por el flujo existente; y un segundo borrador → eliminar. Arrastrar un archivo → subida directa. **No** usar pedidos reales de clientes ni enviar mensajes reales.
**C2. Cámara (con aprobación; conversación de prueba designada por el responsable, nunca un cliente real):** botón «Tomar foto» visible en el compositor; en un móvil abre la cámara trasera; la foto queda en vista previa sin enviarse; enviar la entrega a WhatsApp una sola vez; adjuntos existentes, plantillas, notas de voz y la ventana de 24 h siguen igual. Validar Android y iOS en dispositivo físico (no verificado aún).
**D. Regresión:** los vouchers históricos se listan igual; la barra de progreso logística no cambió; embalaje bloquea subir/enviar/eliminar.

## 5. Ventana y responsables
Ventana de baja actividad acordada; una persona ejecuta y otra verifica; comunicación al equipo de logística antes/después. Duración estimada < 15 min (migración + reemplazo de contenedor).

## 6. Fase 3 (#208, #211, #212)
Detalle en el README. Resumen: `20261208000000` de #212 colisionaba con la migración de borradores → renombrada a `20261219000000`; F3 no modifica el guard ni los CHECK de `order_documents`; F3 mantiene `status <> 'pending_review' ⇒ frozen` en `review_order_document`/`associate_order_document`, por lo que los borradores siguen inertes; los únicos conflictos de fusión son textuales (`migrations.yml`, `migration-manifest.json`). Si F3 se despliega **antes** que esta mejora, la migración de borradores sigue aplicando (orden por versión) y debe re-ejecutarse la CI sobre la pila combinada.

## 7. Cámara directa (#218): validación y límites declarados
- **Código:** un `<input type=file accept=image/* capture=environment>` oculto y un botón con icono de cámara. La foto se prepara con `src/lib/media/camera-photo.ts` y entra por el mismo `stageUpload("image")`, vista previa, restricciones y envío existentes. **No hay envío automático**, ni cambios de backend/BD.
- **Preparación (solo cámara):** JPEG/PNG de hasta 5 MB pasan **sin cambios**; HEIC/WebP u otro formato de imagen, o JPEG/PNG de más de 5 MB, se recodifican a JPEG (lado mayor máx. 2560 px, calidad 0,85 → 0,72 → 0,6, y reducción por pasos hasta 960 px). Si no cabe, no es imagen o no se puede decodificar, se muestra un aviso y no se sube nada. El selector de galería, documentos, vídeo, audio y mensajes **no cambian** (prueba de regresión incluida).
- **Verificado en CI (pruebas automáticas, ver resultados en la PR):** lógica de preparación con decodificador/codificador simulados (unitarias), cableado del compositor (vista previa, sin envío automático, rechazo con mensaje, galería intacta, ventana de 24 h) y claves es/en/ko.
- **NO verificado — PENDIENTE (requiere dispositivos físicos y una conversación de prueba autorizada; no se sustituye por pruebas simuladas):** apertura de la cámara trasera en Android e iOS; comportamiento real de `createImageBitmap`/canvas con fotos reales (incl. HEIC en Safari y orientación EXIF); tamaño/calidad resultantes; envío real a WhatsApp y entrega.
- **Riesgos abiertos:** Safari/Chrome sin soporte de decodificación para un formato → aviso «No se pudo preparar la foto» (el usuario puede adjuntar desde la galería); la recodificación pierde metadatos EXIF y transparencia (irrelevante para fotos de cámara).

## 8. Kit de despliegue y estado de producción (lectura, 2026-12-02 17:2x UTC)
- **Kit listo, no ejecutado:** `docs/orders/voucher-drafts/deploy-kit/` (`PROCEDIMIENTO.md`, `precheck.sh`, `backup.sh`, `postcheck.sh`; dry-run por defecto) reutilizando `ops/deploy/deploy.sh` y `rollback.sh` del repositorio. Protocolo de cámara: `CAMERA-DEVICE-TEST-PROTOCOL.md` (todo PENDIENTE).
- **Imagen candidata:** se construye fuera de la VPS con `.github/workflows/wacrm-integ-candidate-image.yml` (manual, solo artefacto, sin `docker push`; exige que el SHA sea el HEAD de `integ/vouchers-camera-20261202` y contenga la base `1719cfd0`).
- **Producción, solo lectura:** contenedor `wacrm-app-1` = `wacrm-app:orders-ui-1719cfd0` (revisión `1719cfd0`), `healthy`, 0 reinicios, en marcha desde 2026-12-02 05:37Z; alias de red `wacrm-app-1` en `edge_proxy`; contenedor anterior aparcado `wacrm-app-1-prev-20261202T053650Z` (`pr188-62973a82`). Último registro de migración aplicada: `20261207000002` (coincide con la base; la de borradores no está registrada). Disco 85 % (30 GB libres); carga a 15 min ≈ 12 y a 1 min ≈ 8,6 en la lectura (**por encima del umbral 6 del gate: hoy el gate daría NO-GO**; hay que desplegar en la ventana de baja carga).
- **Hallazgo:** en la VPS existe la imagen `wacrm-app:voucher-dnd-c1077483` (construida en el servidor hace ~2 h, ajena a este paquete); no se usa ni se toca.
