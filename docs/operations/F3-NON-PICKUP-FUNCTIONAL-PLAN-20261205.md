# WACRM Fase 3 — Planning funcional: gestión de pedidos no recogidos (decisiones confirmadas)

**Fecha:** 05/12/2026 · **Estado:** decisiones funcionales D-NR-01..04 confirmadas por el dueño del producto; especificación complementaria pendiente de QA y aprobación final de reglas financieras/disposición física. **Alcance:** F3-02, F3-03 y F3-04, sin reemplazar el planning integral v0.2.

**Exclusión expresa:** no modificar, sustituir ni recalcular la plantilla, su envío, ni la fotografía adicional de embalaje. Se dejan fuera del alcance de esta actualización.

## 1. Decisiones funcionales confirmadas

| ID | Decisión confirmada | Interpretación y límite |
|---|---|---|
| D-NR-01 | **20 y 30 días desde la llegada a la agencia de destino** | Día D es la fecha local (America/Lima) de llegada verificada. Se propone D+20 = «En evaluación de oferta» y D+30 = «En abandono». Día D = 0, sin partir de la confirmación del pedido ni del despacho. Los cortes exactos y tratamiento de fechas dudosas se prueban en QA antes de habilitar. |
| D-NR-02 | **Filtro compartido por Logística; Cobranza coordina; Logística confirma retorno; Supervisor resuelve excepciones** | Aclaración confirmada: el filtro se comparte con todos los usuarios habilitados de Logística dentro de la misma cuenta, no es exclusivo de Cobranza. Pueden identificar, ofertar y derivar casos de seguimiento según sus permisos. Cobranza coordina condiciones comerciales/financieras, Logística certifica el retorno físico y Supervisor resuelve excepciones. Compartir filtro no autoriza retener dinero ni vender inventario. Revisar el esquema de roles real antes de implementar. |
| D-NR-03 | **Adelanto según escenario** | Cancelación normal: registrar devolución (habitualmente por Yape) y conservar su comprobante/huella; no ejecutar una transferencia automática. No recogido: Cobranza evalúa los costos y define el tratamiento **según política contractual/legal aplicable**, con revisión/autorización cuando corresponda. No retención predeterminada ni eliminación de pagos. La decisión no constituye aprobación de una retención específica. |
| D-NR-04 | **Salir de filtros activos solamente al marcar «Atendido/Solucionado»** | «Ofertado», «Derivado», «En retorno» y «Retornado» no cierran por sí solos el caso. Mantener historial, motivo, responsable y fecha; permitir reapertura autorizada y auditable. |

## 2. Pantalla y comportamiento

**Ubicación funcional propuesta:** «Seguimiento de no recogidos» accesible desde Confirmados para **todos los operadores habilitados del módulo Logística en la misma cuenta**, con filtros por agencia, fecha de llegada, días en destino, responsable, cuenta y estado de gestión. No es una bandeja exclusiva de Cobranza. No sustituye estados comerciales, financieros ni el tracking de Shalom/Olva.

- **En evaluación de oferta (D+20):** caso abierto, sin recogida acreditada y llegada fiable; cualquier operador logístico habilitado puede identificarlo y coordinar su oferta/derivación; Cobranza conserva la coordinación de condiciones económicas. Etiqueta calculada, no autorización de reventa.
- **En abandono (D+30):** prioridad operativa y revisión de retorno; no cambia propiedad, disponibilidad física ni saldo por sí misma. Si está en retorno, mostrar ambos datos (antigüedad + estado de gestión).
- **Acciones humanas:** «Marcar ofertado», «Derivar», «Iniciar retorno», «Confirmar retornado» (Logística + evidencia), «Atendido/Solucionado» (responsable habilitado + motivo) y «Reabrir» (con motivo, permiso y auditoría). Retornado no equivale a disponible para venta; ofertado no equivale a vendido.
- **Colaboración:** operadores del mismo equipo pueden ver el mismo caso, delegar la derivación a un compañero y registrar quién realizó cada acción. Marcar «Ofertado» o «Derivado» no concede permisos financieros, de retorno o reventa.
- **Bandeja activa:** incluye casos D+20 en adelante sin cierre manual; filtros individuales por etiqueta y etapa, sin ocultar por ofertar/derivar/retornar. **Histórico:** casos solucionados, buscables y auditables.
- **Mensajes:** no crear alertas WhatsApp o notificaciones automáticas adicionales para el personal por estas nuevas etiquetas. El personal revisa y filtra; el comportamiento preexistente de Shalom D+15, F3 D+16 y el legado «abandono D+20» se preserva hasta verificar compatibilidad. Nada de deshabilitar/envíos existentes por implicación.

## 3. Cancelación, cobros y reventa

- **Cancelación normal:** preservar pedido y conversación, motivo y registro de devolución por Yape u otro medio; comprobante, fecha y aprobador/ejecutor cuando aplique. Jamás borrar físicamente el pedido o pagos anteriores para «ocultarlo».
- **No recogido:** Cobranza registra revisión del caso, gastos reales y política aplicada; no convertir automáticamente el adelanto en gasto ni saldo retenido. Cuando existe una disputa o pago sin confirmar, bloquear cualquier ajuste irreversible.
- **Ofertas:** precio base del producto según catálogo/venta y precio efectivamente negociado registrados por separado; no asumir precio mínimo universal ni remate automático. La aprobación de descuentos excepcionales se concreta en un subcontrato de negocio.
- **Retorno físico:** «En retorno» ≠ «Retornado» ≠ «Disponible». Solo Logística confirma la recepción/estado con evidencia; reservar o revender requiere validación de stock, derechos y conciliación.
- **Reventa:** crear pedido nuevo y vínculo auditable con el original; nunca reutilizar su order_id, voucher, pago, guía ni evidencia como si fueran la venta nueva. Reservas deben ser exclusivas y reversibles ante disputa o reaparición del cliente original.

## 4. Compatibilidad con lo ya construido

- **F3-02A/AUD-10:** detector D+16 ya modelado como incidencia; los **filtros D+20/D+30 son un proceso comercial operativo distinto**, no una sustitución. El legado de Shalom muestra abandono D+20: antes de mostrar etiquetas, separar claramente el indicador histórico de tracking y la nueva etiqueta comercial D+30.
- **F3-02B:** no duplicar mensajes existentes D+15; cualquier aviso al asesor ya desarrollado permanece con flag apagada y requiere reconciliar el pedido actual de «sin nuevas alertas».
- **Olva/Otras:** puede no existir evidencia equivalente de primera llegada a agencia. Sin llegada verificable, mostrar «fecha sin confirmar / requiere revisión» y no inventar D+20/D+30.
- **F3-01:** registrar incidencias si procede, pero no sustituir el estado de gestión de Cobranza por el de incidencia.
- **F3-03B/F3-04B/C:** siguen sin terminar; estas cuatro decisiones **no** autorizan ejecutar devoluciones, retenciones, reservas, venta de recuperados ni transferencias.

## 5. Criterios mínimos de aceptación

1. Llegada fiable D: D+19 sin etiqueta, D+20 «evaluación», D+29 «evaluación», D+30 «abandono»; zona America/Lima, DST no aplicable pero verificar límites de medianoche y fechas cruzadas.
2. Recojo confirmado, pedido cancelado, guía corregida o estado de entrega ambiguo **no** genera falsos positivos ni libera inventario.
3. «Ofertado», «Derivado», «En retorno» y «Retornado» siguen visibles en activos; solo «Atendido/Solucionado» los retira de activos, conservándolos en históricos.
4. Todos los operadores habilitados de Logística de la misma cuenta ven y filtran los casos; pueden ofertar/derivar según permisos, con actor trazado. Supervisor resuelve excepciones, Cobranza no puede falsificar recepción física, y otra cuenta no accede.
5. Retornado exige evidencia de recepción física; no se convierte automáticamente en unidad vendible. Una reserva concurrente no puede duplicar venta.
6. Cancelación normal registra devolución sin ejecutar Yape desde WACRM; no recogido abre evaluación de costos sin retener adelanto por defecto.
7. Sin nuevas plantillas de embalaje, mensajes de WhatsApp ni alertas por las etiquetas; la lógica preexistente de Shalom/Olva/pagos continúa sin regresión.
8. Repetir la misma acción con la misma clave es idempotente; historial append-only, cierre y reapertura auditables.

## 6. Pendientes explícitos (no aprobados)

- Fuente de fecha verificable para agencias manuales, historial previo a migraciones y guías corregidas.
- D03/D04/D05/D11/D12/D13/D14/D15: autorización formal de ajustes financieros, elegibilidad física y condiciones de reserva/reventa, gastos a tercero y cliente original que reaparece.
- Identidad real del área Cobranza en base de datos, permisos de Supervisor, umbral efectivo de sincronización y reglas de acceso de Comercial.
- Compatibilidad exacta con política/alertas existentes D+15/D+16/D+20 y alcance a casos históricos.
- Cualquier exclusión/modificación del alcance del planning v0.2 requiere decisión explícita del dueño del producto.

**No-GO:** hasta cerrar pendientes, validación QA en VPS aislada y autorización específica. Sin merge, flags ni despliegue.
