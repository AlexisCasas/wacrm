# WACRM — Fase 3: gestión de excepciones logísticas

**Versión:** 0.2 · 30/11/2026 · **Estado:** propuesta funcional para validación; no autoriza implementación.

Versión Markdown del informe de 12 páginas WACRM_Fase_3_Propuesta_Funcional.pdf. Se documentan las decisiones de negocio, ejemplos ficticios y roadmap para continuidad. La numeración Fase 3 corresponde a la etapa final acordada en la conversación, no a la numeración histórica de la cotización.

## Objetivo y alcance

Completar el control operativo sin reconstruir el flujo existente. Mantener independientes los estados comercial, financiero y logístico; la incidencia es un cuarto eje de control. Conservar pedido original, pagos, evidencias e historial; reutilizar edición, asociación y conversación existentes. Aislamiento por cuenta y permisos efectivos.

| Bloque | Resultado | Prioridad |
|---|---|---|
| F3-01 | Auditoría logística, bandeja y responsables | P0 |
| F3-02 | Alertas por permanencia superior a 15 días | P0 |
| F3-03 | Cancelación tardía: solicitud, autorización y resolución | P1 |
| F3-04 | Recuperación y reventa vinculada | P1 |
| F3-05 | Conciliación, QA integral y despliegue controlado | P1 |

La cotización original excluía reventa automática y anulaciones/devoluciones avanzadas: validar alcance comercial de las ampliaciones.

## Arquitectura funcional

```mermaid
flowchart TD
 A["WACRM: Inbox, pedidos, vouchers, embalaje, pagos, Shalom"] --> B["Motor de detección: reglas, eventos, plazos"]
 B --> C["Auditoría logística: incidencias y responsables"]
 C --> D["Alertas de no recojo"]
 C --> E["Cancelaciones tardías"]
 C --> F["Recuperación y reventas"]
 D --> G["Conciliación y cierre"]
 E --> G
 F --> G
```

Ejemplo: comercial Confirmado, financiero Pago parcial, logístico En destino, incidencia No recogido / En gestión. Ningún eje debe sobrescribir los demás.

## F3-01 — Auditoría logística

Bandeja con búsqueda, filtros de prioridad, área, antigüedad y estado; referencia de pedido o voucher (puede existir voucher sin pedido), responsable, evidencia, causa y acción. Estados Detectada → En gestión → Resuelta, con reapertura y trazabilidad de usuario, fecha y motivo. No cerrar por simple cambio visual.

### Ejemplo conceptual (datos ficticios)

42 incidencias abiertas, 8 de prioridad alta, 27 resueltas en el período.

| Referencia | Incidencia | Prioridad | Edad | Área |
|---|---|---|---|---|
| PED-1042 | Voucher sin coincidencia | Alta | 2 días | Logística |
| PED-1087 | No recogido | Alta | 19 días | Comercial |
| PED-1091 | Dato requerido ausente | Media | 1 día | Logística |
| PED-1103 | No encontrado en Shalom | Alta | 3 días | Logística |
| PED-1120 | Pago por conciliar | Alta | 1 día | Supervisor |
| VCH-0342 | Voucher sin pedido | Media | 5 h | Logística |

PED-1042: revisar archivo y candidatos, confirmar vínculo inequívoco mediante función existente; si no, mantener abierta.

### Catálogo inicial (umbrales y severidad por validar)

| Código | Detección | Acción |
|---|---|---|
| AUD-01 | Voucher sin pedido | Asociación manual |
| AUD-02 | Match ambiguo | Revisar candidatos |
| AUD-03 | Error OCR | Corregir/reprocesar |
| AUD-04 | Datos incompletos | Completar según etapa |
| AUD-05 | Confirmado sin avance | Revisar antigüedad |
| AUD-06 | Voucher sin embalaje | Completar preparación |
| AUD-07 | Plantilla fallida | Revisar/reintentar |
| AUD-08 | No encontrado en Shalom | Validar guía |
| AUD-09 | Seguimiento desactualizado | Revisar sincronización |
| AUD-10 | No recogido | Gestionar contacto |
| AUD-11 | Pago incierto | Conciliar sin duplicar |
| AUD-12 | Cancelación tardía | Gestionar solicitud |
| AUD-13 | Asociación incongruente o duplicada | Verificar vínculo |
| AUD-14 | Entregado con saldo pendiente | Gestionar cobranza |
| AUD-15 | Guía emitida ausente del sistema | Conciliar fuente externa autorizada |

AUD-15 depende de una fuente suficientemente completa de guías emitidas; no puede garantizarse con tablas internas únicamente. Evitar falsos positivos mediante umbrales por etapa y exclusión de casos no aplicables. DNI ausente no bloquea por sí solo la confirmación comercial.

## F3-02 — Alertas de no recojo

```mermaid
flowchart LR
 A["Día 0: primera llegada confirmada"] --> B["Día 12: preventivo propuesto"]
 B --> C["Día 16: alerta por superar 15 días"]
 C --> D{"Recojo confirmado"}
 D -->|Sí| E["Resolver alerta"]
 D -->|No| F["Mantener gestión y seguimiento"]
```

15 días calendario, America/Lima; no reiniciar plazo por consultas repetidas. Avisar a Logística, vendedor y cliente mediante plantilla aprobada. El día 12 y cadencia no están aprobados. Mantener seguimiento Shalom, deduplicar alertas por evento, validar vigencia antes del envío y registrar resultado. No notificar con estado desactualizado o recojo confirmado. No cancelar ni finalizar automáticamente por plazo.

Ejemplo ilustrativo de plantilla: «Hola, [nombre]. Tu pedido [referencia] permanece en la agencia de destino desde hace 16 días. Por favor, comunícate con nosotros para coordinar el recojo. Si ya lo recogiste, avísanos para verificarlo.»

## F3-03 — Cancelación tardía

| Situación | Tratamiento propuesto |
|---|---|
| Confirmado sin voucher ni embalaje | Cancelación comercial existente |
| Voucher asociado | Conservar vínculo, revisar situación física |
| Embalaje notificado | Solicitud tardía y revisión de evidencias |
| En tránsito | Gestionar recuperación o entrega |
| En destino | Gestionar retiro, devolución o recuperación |
| Finalizado | Posventa excepcional, no cancelación ordinaria |

```mermaid
flowchart TD
 A["Solicitud: motivo y solicitante"] --> B["Evaluar voucher, embalaje, Shalom y pagos"]
 B --> C{"Autorización (D05 pendiente)"}
 C -->|Rechazada| D["Continuar operación"]
 C -->|Aprobada| E["Gestionar consecuencias físicas y financieras"]
 E --> F["Cierre documentado"]
```

No borrar evidencia ni pagos ni falsear tracking. D03 y D05 bloquean resolución definitiva; hasta entonces solo detección, solicitud y evaluación.

## F3-04 — Recuperación y reventa

Bandeja propuesta: En evaluación, Disponible, Reservado, Revendido; mostrar producto, referencia original, ubicación, precio original, adelanto y días en destino. El nuevo cliente negocia un precio flexible (D06); mínimo pendiente. No sobrescribir pedido original: nuevo order_id, pagos y trazabilidad independientes, vínculo con origen; evitar doble reserva y doble venta.

```mermaid
flowchart TD
 A["No recojo vencido"] --> B["Evaluar y contactar cliente"]
 B --> C{"Recoge el cliente original"}
 C -->|Sí| D["Cerrar alerta y continuar"]
 C -->|No| E["Verificar autorización y disponibilidad"]
 E --> F{"Modalidad por definir D04"}
 F --> G["Retorno e inspección"]
 F --> H["Reventa en destino si Shalom permite y confirma"]
 G --> I["Reserva y nueva venta vinculada"]
 H --> I
 I --> J["Conciliación y cierre"]
```

La permanencia superior a 15 días no habilita automáticamente disposición del bien o retención del adelanto. Verificar condiciones aceptadas y normativa aplicable. Reventa en destino es propuesta condicionada a capacidad real de Shalom, no confirmada. Revalidar disponibilidad y autorización antes de reservar o vender.

### Ejemplo económico ficticio

Venta original S/250; adelanto S/30; nueva venta S/200; gastos adicionales S/15. Descuento 20%.

| Escenario | Recuperación | Diferencia vs original |
|---|---:|---:|
| Adelanto pendiente o devuelto | S/185 | -S/65 |
| Retención procedente y autorizada (hipótesis) | S/215 | -S/35 |

No incluye adquisición, impuestos ni margen; no representa utilidad ni política aprobada. El adelanto pendiente no se considera ingreso recuperado.

## Registro de decisiones

| ID | Decisión | Estado |
|---|---|---|
| D01 | 15 días calendario desde primera llegada confirmada | Aprobada |
| D02 | Avisar a Logística, vendedor y cliente; plantilla aprobada | Aprobada |
| D03 | Tratamiento del adelanto original | Pendiente |
| D04 | Recuperación física o reventa en destino | Pendiente |
| D05 | Quién autoriza cancelación y reventa | Pendiente |
| D06 | Precio negociable; mínimo por definir | Aprobada |
| D07 | Datos obligatorios por etapa operativa | Aprobada |

### Preguntas centrales pendientes

- D03: ¿Devolución total/parcial, aplicación a otra compra o retención cuando proceda? ¿Quién registra y autoriza?
- D04: ¿Retorno al almacén o reventa en destino? ¿Qué evidencia de Shalom y del estado del producto basta?
- D05: ¿Comercial solicita, Logística verifica y Supervisor aprueba? ¿Qué excepciones o límites de monto se delegan?

### Preguntas complementarias (todas pendientes)

| ID | Pregunta | Propuesta inicial |
|---|---|---|
| D08 | ¿Recordatorio preventivo día 12 u otro? ¿Reintentos y escalamiento? | Día 12 opcional; definir cadencia |
| D09 | ¿Tiempo máximo sin voucher, embalaje, tracking o actualización? | Umbrales por etapa y cuenta |
| D10 | ¿Campos indispensables por etapa y quién corrige? | Reutilizar edición; DNI no bloquea venta |
| D11 | ¿Precio mínimo o aprobación bajo cierto margen? | Límite configurable si se acuerda |
| D12 | ¿Elegibilidad con adelanto parcial, sin pago o pago completo? | Evaluación diferenciada, no automática |
| D13 | ¿Quién asume flete, retorno, almacenaje y gastos? | Registrar por separado y definir responsable |
| D14 | ¿Cliente original reaparece tras reserva/reventa? | Revalidación y resolución manual documentada |
| D15 | ¿Reventa parcial multiproducto, daños o pérdidas? | Control por línea/unidad y resultado físico |
| D16 | ¿Fuente Shalom para guías faltantes y cambio de destinatario? | Verificar capacidades y permisos |
| D17 | ¿Casos históricos y quién ve/asigna/cierra/reabre? | Piloto por cuenta, permisos y revisión humana |

## Roadmap y gates

| Incremento | Entregable | Dependencia principal |
|---|---|---|
| F3-00 | Auditoría técnica y baseline | Sin bloqueo funcional |
| F3-01A/B/C | Modelo, reglas y bandeja | Sin bloqueo funcional; precisar reglas D09/D10/D17 para activación |
| F3-02A/B | Contador, alertas y escalamiento | Precisar D08 |
| F3-03A | Detección y solicitud | Sin bloqueo funcional |
| F3-03B | Autorización y resolución | D03, D05 |
| F3-04A | Candidatos a reventa | Sin bloqueo funcional |
| F3-04B | Disponibilidad y reserva | D04, D05 |
| F3-04C | Nueva venta y conciliación | D03, D04, D05 |
| F3-05 | Conciliación, QA integral y despliegue | Incrementos anteriores |

Cada incremento requiere alcance técnico aprobado, PR independiente, CI y QA aislado sintético. Validar aislamiento por cuenta, permisos, concurrencia, reintentos, no duplicación de pagos/alertas, trazabilidad y regresión Inbox. Despliegue VPS mediante Claude Code con autorización, respaldo, flags por cuenta, piloto y rollback.

## Fuentes y límites

- Plan de implementación WACRM + InkaClick, pp. 4, 10, 12, 17.
- Cotización Integración Comercial + Logística LORTEG/InkaClick, pp. 5–7, 9.
- Informe de propuesta funcional v0.2, 12 páginas, y decisiones D01–D07 de la conversación.
- Antecedente de conciliación: [InkaClick issue #8](https://github.com/AlexisCasas/InkaClick-Saas/issues/8).
- [PR #183](https://github.com/AlexisCasas/wacrm/pull/183) y [PR #184](https://github.com/AlexisCasas/wacrm/pull/184), observados abiertos en borrador en la revisión previa.

F3-00 debe verificar release productivo, consolidación de ramas, alertas ya existentes, repositorio operativo de auditoría, permisos y capacidades Shalom. No se confirma despliegue ni existencia productiva de los módulos propuestos. Las pantallas y cifras son conceptuales.

**Siguiente paso:** aprobar alcance de F3-00 en solo lectura. Este documento no modifica código ni autoriza migraciones, merge o despliegue.
