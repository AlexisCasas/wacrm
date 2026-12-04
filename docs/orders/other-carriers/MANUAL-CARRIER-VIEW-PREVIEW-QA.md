# Otras agencias — vista independiente de boletas — revisión local

**Estado:** componente READ ONLY añadido en GitHub; no montado ni probado. Ningún despliegue.

## Nuevo archivo
`src/components/orders/logistics/manual-carrier-documents-preview.tsx`.

Esta vista consulta la modalidad del pedido y **solo si es manual** lee las boletas de la nueva API logística. Para Shalom retorna `null` sin leer documentos manuales. Muestra agencia, nombres de documentos y un botón de visualización deshabilitado. No añade acciones de subida, envío, embalaje, cancelación ni cambio de estado.

## Integración controlada
- No montar este componente junto con los botones actuales de Shalom como si ambos flujos estuvieran activos.
- Antes de integrarlo, desarrollar un gate único por pedido que distinga estado `manual` y `shalom`; Shalom debe mantener idéntica la pantalla, APIs, reglas y automatización.
- Si la modalidad no se puede consultar, mostrar error y no permitir acciones manuales.
- Mantener el selector deshabilitado durante la vista previa y ambas rutas de envío OFF.
- Los botones del flujo manual se habilitarán solamente tras superar QA local de SQL, permisos y mensajería mock.
- Los pagos siguen siempre visibles e independientes de la boleta de transporte.

## Criterios de QA
1. Sin modo / modo Shalom: vista de boletas manuales oculta, sin llamada a documentos manuales.
2. Modo Manual con Olva o cualquier otro nombre: agencia y documentos del pedido, sin catálogos fijos.
3. Permisos 401/403/404: no revelar agencia ni documentos.
4. Error de backend 503: estado de error, cero acciones.
5. Botón 'Ver' deshabilitado: no abre URLs ni carga documentos.
6. Test de cambio de pedido: evitar resultados obsoletos tras cerrar/cambiar el drawer.
7. No se ejecutan POST, OCR, Shalom poll, envío WhatsApp, pagos ni transferencias.
8. Validar lint, typecheck, compilación, render visual y regresión de Shalom local.

**Bloqueo actual:** el selector está montado solo detrás de un flag de vista previa; esta vista manual adicional todavía no se monta. Antes de desplegar exige QA local integral, comprobación de ramas recientes y autorización explícita.
