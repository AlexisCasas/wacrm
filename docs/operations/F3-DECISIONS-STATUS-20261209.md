# Fase 3: estado de las decisiones D03–D05 y D08–D17 (09/12/2026)

**Limitación:** el original `WACRM_Fase_3_Propuesta_Funcional(3).pdf` (v0.2) no está disponible en el repositorio, en Drive ni en el servidor.
La columna «propuesto» sale de `F3-BUSINESS-DECISIONS-PROPOSAL-D03-D17.md` (que cita una copia «(2)»); no está contrastada con el original.

## A. Confirmado por el dueño (05/12, 08/12 y 09/12) e implementado, apagado

| Regla | Dónde |
|---|---|
| D+16 incidencia, D+20 evaluación de oferta, D+30 abandono, desde la primera llegada verificada, hora de Lima | `20261211000000`, `20270101000000` |
| Bandeja compartida por Logística; Cobranza sigue y negocia; Logística certifica la recepción; Supervisor las excepciones | `20270101000000`, `20270103000000` |
| Cancelación normal: registrar la devolución hecha por su canal; no recogido: evaluar costos y decidir, sin retención automática | `20270102000000`, `20270103000000`, `20270109000000` |
| El caso sigue activo hasta «Atendido/Solucionado» | `20270101000000` |
| Conservar pedido, vouchers, pagos, evidencias y tracking; no tocar plantillas ni fotos de embalaje | Guardas y pruebas de cada módulo |
| D04: verificar, reservar en exclusiva y preparar propuesta; sin operación de venta | `20270104000000`, `20270112000000` |

**Avisos internos.** El acuerdo del 05/12 pide **no crear alertas nuevas** al personal por estas etiquetas. Por ser posterior, se aplica: el aviso
al asesor de F3-02B queda apagado y sin ejecutor. Si el PDF exige ese aviso, hay que decirlo expresamente (opción en la tabla C).

## B. Propuesto, no aprobado (no se convirtió en regla)

D03 devolución íntegra por defecto · D05 quien solicita no autoaprueba · D08 sin mensaje D+12 · D09 48 h / 24 h / 48 h · D10 obligatoriedad por
etapa · D11 descuentos con Supervisor · D12 elegibilidad por pago · D13 la empresa asume los gastos · D14 detener la venta si el cliente
reaparece (la parada y el bloqueo **sí** existen; la restitución no) · D15 inventario por unidad (la granularidad **sí** se implementó; vender no) ·
D16 sin reventa en destino · D17 piloto por cuenta.

## C. Sin autorización: opciones e impacto

| Decisión | Opciones | Impacto |
|---|---|---|
| D03 quién retiene un adelanto | (a) nadie: solo devolver o dejar pendiente · (b) Supervisor con política escrita | (a) es el estado actual; (b) requiere política y revisión legal antes de habilitar |
| D05 quién aprueba y ejecuta una anulación tardía | (a) un Supervisor nombrado hace ambas · (b) aprueba uno y ejecuta otro | (a) solo cargar aprobadores y encender; (b) un cambio pequeño en la base |
| D08 avisos al cliente | (a) solo el D+15 actual · (b) además D+12 · (c) D+16 en lugar de D+15 | (b) y (c) exigen plantillas Meta aprobadas; (c) apagar D+15 antes para no duplicar |
| D09 plazos AUD-05/06/09 | (a) dejar apagadas · (b) simular 48/24/48 h y revisar el resultado | (b) no crea incidencias; permite decidir con datos |
| D10 datos obligatorios AUD-04 | lista por etapa (el DNI no puede ser obligatorio para confirmar) | sin lista, AUD-04 sigue apagada |
| AUD-11 «pago incierto» | (a) registrado sin confirmar más de N horas · (b) otra definición | (a) ya está preparada; falta N |
| AUD-13 asociación incongruente | definir qué la vuelve incongruente | sin criterio no se detecta |
| D11 precio mínimo | (a) sin mínimo · (b) bajo costo requiere Supervisor | (b) requiere registrar el costo |
| Venta de un producto recuperado | quién autoriza y bajo qué condiciones legales | sin esto no existe la operación de venta |
| D12–D15, D17 | ver propuesta | no bloquean encender la identificación ni la verificación |
| D16 / AUD-15 | fuente completa y autorizada de guías de Shalom | sin fuente, apagadas |
| Aviso interno al asesor | (a) no (acuerdo 05/12) · (b) sí | (b) hay que construir su ejecutor |
