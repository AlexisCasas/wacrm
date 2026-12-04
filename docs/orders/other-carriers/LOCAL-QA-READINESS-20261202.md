# WACRM Otras agencias — auditoría de preparación para QA local

**Estado: NO-GO para habilitar en operadores y para producción.** Esta revisión es estática de la rama GitHub. No representa build PASS, PostgreSQL PASS ni ejecución local.

## Evidencia actual
- Rama: `feat/other-carriers-manual-foundation-20261202`.
- La consulta de GitHub Actions sobre esta rama devolvió **0 ejecuciones** al realizar esta revisión. No hay CI PASS demostrable.
- Los cambios recientes montan un selector y lista de boletas exclusivamente cuando `NEXT_PUBLIC_WACRM_MANUAL_CARRIER_UI_PREVIEW=true`; selección y acciones todavía no están habilitadas.
- Agregado `manual-carrier-ui-gate.ts` y pruebas unitarias para impedir que respuesta inválida/503/ausente se interprete como modalidad Shalom válida. **Todavía NO conectado a la pantalla**.

## Bloqueos antes de activar manual
1. El drawer actual todavía monta el panel existente de Logística y `ShalomSection` para todos los pedidos. Con la vista previa activada, un pedido manual puede seguir viendo controles existentes. Implementar separación por modalidad **antes de habilitar escritura**, sin cambiar el comportamiento para Shalom.
2. Las migraciones nuevas aún no se probaron juntas en un PostgreSQL local. Auditar dependencias, creación de FK/funciones/RLS, bloqueos y SQL de migración por orden.
3. Los servicios nuevos de WhatsApp aún no se comprobaron con Meta/ManyChat falsos. Probar idempotencia, envío confirmado/fallido/incierto, caída después del proveedor y cero doble envío.
4. Las boletas no deben validar pagos ni entrar a OCR/Shalom; asegurar controles de privacidad, firma de URL, políticas de medio y rol logístico.
5. No se ha comprobado versión contra ramas recientes de vouchers, cámara y Fase 3.
6. Filtro manual visual pendiente de integrar. La API nueva consulta pendientes sin corte de antigüedad; no modificar `/api/orders/confirmed`.
7. Componentes nuevos de preview aún no tienen pruebas de render ni accesibilidad.
8. Revisar reglas de permisos de supervisor y perfil en SQL con esquema real; ninguna autorización debe confiar en el navegador.
9. **No interpretar la ausencia de una fila de modo como un error**: la API exitosa traduce correctamente a Shalom. **Sí bloquear** si GET falla o devuelve datos inconsistentes.

## Orden recomendado de QA local
1. Clonar rama en equipo autorizado con dependencias offline o controladas; levantar contenedores y PostgreSQL local completamente independientes.
2. Verificar e instalar migraciones 00000..00012 en orden en DB ficticia, registrar salida exacta y rollback.
3. Typecheck, lint, unit tests y build; corregir fallos antes de seguir.
4. Tests unitarios del gate y de autorización; pruebas SQL/RLS de Logística, Supervisor, Comercial, Viewer y otra cuenta.
5. Regresión de Shalom: pedido sin modo, pedido explícito Shalom, guías, voucher/OCR, plantillas, pagos y estados.
6. Camino manual: agencia libre, boleta, embalaje, plantilla simulada, Procesado, Finalizado, reapertura, filtro y datos antiguos.
7. WhatsApp simulado sin credenciales ni destinatarios reales; inyectar errores inciertos, duplicados, cortes de red y concurrencia.
8. Capturas comparativas de UI con flag preview OFF/ON a 1366 y 1600 px, sin controles Shalom para pedidos manuales al habilitar funcionalidad.
9. No declarar PASS sin evidencias verificables; no desplegar ni activar flags de producción sin autorización explícita.

## Alcance fuera de discusión
Shalom predeterminado, su lógica y pantallas vigentes sin cambios de comportamiento. La mejora aplica únicamente a Olva y otras agencias con modalidad manual explícita.
