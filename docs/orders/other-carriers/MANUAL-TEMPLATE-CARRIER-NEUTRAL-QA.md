# WACRM — plantillas neutrales para Olva y Otras agencias

**Estado:** corrección publicada en rama GitHub. Compilación, SQL y QA local todavía NO ejecutados.

## Riesgo detectado
La ruta manual rechazaba `shalom_number` y `shalom_code`, pero podía preparar una plantilla aprobada cuyo cuerpo o encabezado estático dijera «Shalom». Enviar ese texto a un cliente de Olva sería incorrecto.

## Protección añadida
- Antes de registrar o enviar, el preparador MANUAL rechaza plantillas cuyo nombre, texto fijo del cuerpo, encabezado o variables configuradas indiquen explícitamente Shalom.
- No modifica las plantillas existentes ni el preparador/emisor Shalom.
- La protección es deliberadamente conservadora: si una plantilla es específica de Shalom, el administrador deberá contar con una variante aprobada y neutral para Otras agencias. No se cambia ni reescribe automáticamente el texto.
- Los encabezados multimedia siguen bloqueados por la integración manual actual.

## QA local que se debe ejecutar
1. Plantilla de embalaje neutral y aprobada -> preparación normal (Meta mock).
2. Nombre, encabezado o cuerpo con Shalom -> error `shalom_specific_template` antes de claim o envío.
3. Campos `shalom_number` o `shalom_code` -> mismo rechazo.
4. Variantes por saldo: verificar ambas plantillas; no omitir saldos ni inferir pagos a partir de boletas.
5. Shalom mantiene su selección actual y puede utilizar sus propias plantillas, sin cambio de comportamiento.
6. Ejecutar `bash scripts/qa-other-carriers-static-local.sh`, migraciones SQL y regresión con datos ficticios en QA local aislado.

**NO-GO:** no habilitar flags, mensajes reales o producción sin pruebas.
