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
- **Base de datos (solo si hace falta):** `docs/orders/voucher-drafts/ROLLBACK.sql` en una transacción: mueve los `draft`/`discarded` a `rejected` (historial conservado), remapea los 3 eventos nuevos, reconstruye el CHECK de eventos sin los tipos nuevos, restaura `voucher_shape`/`status_check` y elimina las 4 funciones. Restaurar la definición previa de `order_documents_guard()` desde `20261204000003` (paso indicado en el propio script). **Nada se borra.**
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
- **Código:** un `<input type=file accept=image/* capture=environment>` oculto y un botón con icono de cámara; la foto entra por el mismo `stageUpload("image")`, vista previa, restricciones y envío existentes. No hay envío automático ni cambios de backend/BD.
- **Verificado por lectura de código:** claves `takePhoto` en es/en/ko; reutiliza el límite de 5 MB por imagen y la deshabilitación por ventana de 24 h/permisos (`inputsDisabled`).
- **NO verificado (requiere dispositivos físicos y una conversación de prueba autorizada):** apertura de la cámara en Android/iOS, formato real de la foto (iOS puede entregar HEIC al elegir de la galería; WhatsApp solo acepta JPEG/PNG), envío real a WhatsApp.
- **Riesgos abiertos:** (1) no hay validación de tipo MIME en el compositor, solo `accept`; (2) las fotos de cámara modernas pueden superar los 5 MB y se rechazan con un aviso, sin reducción automática de tamaño. Propuesta: validar JPEG/PNG y comprimir en el cliente (cambio de código aparte, no incluido).
