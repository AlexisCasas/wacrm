# RELEASE-TRAIN-01 - Integración, regresión y QA

Estado: **propuesta**. No se ha creado la rama de integración ni fusionado nada. Despliegue individual de ORD-CANCEL-UI-01 suspendido por decisión del Product Owner.

## 1. Estrategia de integración
1. Cada funcionalidad sigue en su rama y su PR. `#193` y su imagen candidata se conservan; esa imagen **ya no será la que se despliegue**.
2. Rama futura `integ/release-train-01`, creada desde la revisión que esté en producción el día de crearla (hoy `62973a82`), nunca desde `main`.
3. Entra solo lo que figure en una lista aprobada por escrito, con PR y SHA exactos.
4. Un merge por funcionalidad (`--no-ff`), en este orden: A, luego B, luego C si se publica y aprueba, luego cada corrección S aprobada. Cada paso exige CI completo en verde antes del siguiente.
5. El manifiesto de migraciones se resuelve en la rama de integración conservando todas las entradas en orden de versión.
6. Las correcciones se hacen en la rama de la funcionalidad y se vuelven a integrar; no se corrige solo en integración.
7. Antes de la validación final se congela la rama: un SHA, una imagen construida fuera del servidor, un conjunto de migraciones.
8. Cada migración debe funcionar con la aplicación anterior (solo ampliar), para que volver a la imagen anterior sea posible.
9. Los PR cuyo código ya está en producción se cierran aparte, con autorización, para que no se confundan con pendientes.

Pendiente de resolver antes del paso 4: si B entra completo o por etapas, dado que su disparador no es inerte.

## 2. QA existente en el servidor: **no apto (bloqueo)**
Auditoría de solo lectura de la definición de contenedores; no se arrancó ni consultó nada.

| Criterio | Resultado |
|---|---|
| Redes y volúmenes separados de producción | Sí en los cuatro entornos encontrados |
| Encendido | Ninguno; sin reinicio automático |
| Sin datos reales | **No cumplido**: al menos un entorno no puede considerarse libre de datos reales (registro previo, no re-verificado hoy); la procedencia de los demás no está verificada |
| Esquema actual | No acreditado: todos se crearon antes de la revisión productiva; su esquema no se consultó |
| Capacidad | **No cumplido**: comparten CPU, disco y núcleo con producción, cuya carga supera el límite acordado |

No se debe arrancar ninguno. La eliminación o saneamiento de esos datos requiere decisión y autorización aparte.

## 3. Alternativa propuesta
**3A. Regresión automática en runners desechables de GitHub (recomendada primero).**
Base de datos creada desde las migraciones, datos sintéticos, la aplicación compilada del SHA integrado, navegador automatizado, y dobles locales para WhatsApp, el transportista y las integraciones. Sin secretos ni acceso a producción. Ya hay antecedentes en el repositorio para base desechable y arneses parciales.
Límite: no sirve para medir rendimiento ni para revisión manual.

**3B. Servidor temporal separado (antes de aprobar el despliegue).**
Para revisión manual y rendimiento con volumen sintético. Tiene coste y requiere que el propietario lo cree; se destruye al terminar.

Condiciones para aceptar un QA: servidor o runner distinto del productivo; datos generados; credenciales propias o falsas; salida de red hacia proveedores reales bloqueada; mismo SHA e historial de migraciones; destrucción reproducible.

## 4. Regresión integral
Estados actuales: «unitarias» = en CI; «con base» = existen pero hoy se omiten en CI; «navegador» = no ejecutado para este tren.

| Área | Escenarios mínimos | Hoy | Hace falta |
|---|---|---|---|
| Pedidos | Confirmar (un producto y varios), doble envío sin duplicado, listado con filtros, búsqueda y paginación, edición, quitar de la lista, corte histórico | Unitarias; QA sintético de exclusión | Flujo en navegador |
| Pagos y cobranza | Registrar, confirmar, rechazar, anular, corregir pago y total, reintento sin duplicar, saldo y estado, filtros | Unitarias; 8 archivos omitidos | Job con base; navegador |
| Logística y Shalom | Voucher, embalaje, evidencia, plantillas, guía, seguimiento, en destino, incidencias y no recojo con interruptor apagado y encendido | Unitarias; 14 archivos omitidos | Job con base; doble del transportista |
| Inbox | Listado por rol, búsqueda, no leídos, filtros por estado y cobranza, derivación comercial/logística, tiempo real | Unitarias; algunos omitidos | Navegador con dos usuarios |
| WhatsApp | Webhook entrante, estados, plantillas, audio, llamadas, reentrega sin duplicar | Unitarias | Doble del proveedor; prueba de reentrega |
| Integraciones | Entrega de pedidos al sistema externo, exportación a hojas de cálculo, anuncios, automatizaciones y flujos (se detienen al confirmar) | Unitarias; algunos omitidos | Dobles locales; verificar que nada sale a producción |
| Permisos | Matriz rol × área × cuenta para lectura y escritura; visor; aislamiento entre cuentas; escritura directa a tablas | Unitarias; QA de exclusión | Matriz automatizada sobre base |
| Migraciones | Desde cero; sobre un esquema igual al de producción; aplicación anterior contra esquema nuevo | Desde cero en CI | Las otras dos |
| Rendimiento | Listado del Inbox y estados de pedido con volumen sintético; actualización de último mensaje; disparadores de envíos | No existe | Servidor 3B y línea base |

### Criterios de salida
1. CI completo en verde sobre el SHA congelado, sin reintentos sin explicar.
2. Suites con base ejecutadas: cero fallos, o cada fallo documentado y aceptado.
3. Escenarios de navegador en verde.
4. Matriz de permisos sin diferencias no previstas.
5. Rendimiento dentro de umbrales aprobados (propuesta en #195).
6. Ensayo en QA de despliegue y de vuelta atrás.
7. Control de capacidad del servidor en verde tres veces seguidas.
8. Aprobación escrita del Product Owner.

## 5. Qué se necesita antes de desarrollar
1. Lista aprobada de funcionalidades y SHA (A, B, C, correcciones S).
2. Autorización para construir la regresión 3A (incluye el job de las suites con base).
3. Decisión sobre el servidor 3B.
4. Decisión sobre los entornos antiguos del servidor y sus datos.
5. Coordinación con la sesión que desarrolla F3-02B.
