# WACRM — Otras agencias: separación de controles por modalidad

**Estado:** código publicado en rama aislada; sin ejecución de build/SQL/QA ni despliegue.

## Cambio de este incremento
- Nuevo `CarrierOrderSections` ubicado en el mismo lugar del detalle de pedido que los tres paneles anteriores.
- Con `NEXT_PUBLIC_WACRM_MANUAL_CARRIER_UI_PREVIEW` apagado: monta exactamente `LogisticsPanel`, `ShalomSection`, `PaymentsSection` en orden, sin petición adicional de modalidad.
- Vista previa encendida: consulta modalidad vía API protegida; respuesta válida `shalom` conserva módulos originales; `manual` monta únicamente selector de lectura y boletas de lectura, además de Pagos. **No monta Logística ni Shalom existentes sobre un pedido manual en preview.**
- Si la modalidad no se puede verificar, bloquea ambos paneles operativos, mantiene Pagos y muestra error. No convierte errores a Shalom.
- JSX preexistente de la vista previa corregido agrupando los dos componentes, evitando hermanos sin un único nodo.

## Restricciones actuales
1. El selector permanece `allowWrite=false`, todas las APIs de escritura mantienen flags OFF.
2. Se trata de una vista previa exclusivamente; NO habilita boleta, embalaje, finalización ni WhatsApp.
3. El filtro visual Manual todavía no está integrado.
4. La interfaz real y la base de datos NO han sido verificadas mediante QA.
5. Los cambios en el drawer no suponen cambios en las funciones server-side de Shalom, pero no sustituyen las pruebas de regresión.
6. No activar `NEXT_PUBLIC_WACRM_MANUAL_CARRIER_UI_PREVIEW` en producción sin migraciones compatibles, evaluación de dependencias y aprobación expresa.

## Pruebas QA LOCAL obligatorias
- [ ] Flag ausente: DOM, orden de secciones y peticiones iguales a base; sin consulta de modalidad.
- [ ] Flag activo + Shalom implícito/explicito: mismas acciones, ninguna API manual de escritura.
- [ ] Flag activo + Manual (Olva/Mercosur): boletas manuales y Pagos visibles; secciones Shalom/Logística legacy NO montadas.
- [ ] Flag activo + 401/403/404/503 / respuesta malformada: no hay botones operativos de Shalom ni Manual.
- [ ] Cambio de pedido: no aparecen datos de pedido anterior.
- [ ] Roles logística, supervisor, comercial y viewer; sin filtración de información.
- [ ] Responsive y accesibilidad a 1366/1600 px; scroll en detalle del pedido.
- [ ] `tsc`, `lint`, build y tests locales con mocks; comprobar que JSX compile.
- [ ] PostgreSQL local con migraciones auditadas y RLS sin credenciales reales.
- [ ] Regresión de Shalom de extremo a extremo y comparación con base productiva actual.

**NO-GO:** CI, typecheck, SQL y pruebas visuales siguen pendientes. Producción y Shalom existentes no se modificaron ni desplegaron.
