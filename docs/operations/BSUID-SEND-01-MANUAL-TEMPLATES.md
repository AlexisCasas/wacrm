# BSUID-SEND-01 — Plantillas manuales para usuarios que ocultan su número

## Alcance y problema
Incidente observado en Inbox: un operador abre una conversación recibida desde anuncio Meta; WACRM muestra @username pero no teléfono; el envío de plantilla devuelve `bsuid_not_authorized`. Añadir el teléfono real manualmente permite el envío porque se utiliza el transporte normal por número.

**Objetivo:** desde la conversación, seleccionar una plantilla aprobada y enviarla a un BSUID activo aun fuera de la ventana de 24 horas, sin exigir editar el celular. **No** habilitar automatizaciones, IA, campañas, Flows ni API pública.

Casos reportados, para comprobar solo en producción con acceso autorizado: 976424219 (reproducción), 968983758 y 937355578. No asumir que el contacto existe con ese número ni emparejar registros por sufijo/nombre; el identificador de conversación y la identidad activa deben verificarse.

## Código
- `src/lib/whatsapp/send-message.ts`: solo solicitudes de `origin='manual_reply'` con `messageType='template'` activan `manualTemplate`.
- `src/lib/whatsapp/recipient.ts`: conserva prioridad para teléfono válido. Cuando solo hay BSUID, verifica switch existente, actor agente de la cuenta y pertenencia del contacto; luego consulta RPC privada `bsuid_manual_template_send_check`. Un no, nulo o error bloquea **antes de Meta**; el origen automático no puede entrar.
- `supabase/migrations/20270203000000_bsuid_manual_templates.sql`: añade bandera `agents_manual_templates_enabled` apagada por defecto a `bsuid_pilot_scopes`. RPC `service_role` verifica la scope habilitada (cuenta/número/WABA), contacto no bloqueado, identidad BSUID activa y máximo 12 intentos autorizados por contacto por hora. El registro de auditoría es previo a Meta e incluye fallos posteriores; sin reintento automático.
- No cambia contratos de contactos ni modifica teléfonos. No necesita nueva pantalla: operador usa Plantillas existente.
- La ventana de 24 h sigue gobernando respuestas libres; esta habilitación especial corresponde solo a plantillas aprobadas. No garantiza entrega por Meta.

## Activación y preflight (Claude Code / VPS)
1. Confirmar rama y SHA, CI verde y que el PR esté fusionado **antes** de producir una imagen. Congelar commit de producción y preparar reversión de imagen. No enviar plantillas de prueba sin autorización de negocio.
2. Leer en producción `whatsapp_config`, `bsuid_pilot_scopes`, migraciones instaladas y registros `contact_identities` únicamente en **solo lectura**, con números enmascarados. Comprobar cuál scope está habilitada y que la migración 080 está aplicada. No inventar account_id, WABA ni phone_number_id.
3. Verificar en una base aislada la migración y sus funciones, privilegios, predicados, límite de concurrencia y que aplicación previa no cambia flags existentes.
4. Verificar que la migración 20270203 no esté previamente registrada y revisar el ledger/reconciliación actual de migraciones. Aplicar **solo** `20270203000000_bsuid_manual_templates.sql` con transacción y checksum comprobado; no ejecutar migraciones ajenas ni repetir otras ya reconciliadas.
5. Publicar imagen del SHA aprobado, comprobar /health y reinicios. **La bandera sigue apagada**, por lo que no hay cambio funcional hasta el paso siguiente.
6. Habilitar SOLO el scope identificado en las comprobaciones, bajo aprobación del responsable:
```sql
UPDATE public.bsuid_pilot_scopes
   SET agents_manual_templates_enabled = true
 WHERE account_id = '<account_id_real>'
   AND phone_number_id = '<phone_number_id_real>'
   AND waba_id = '<waba_id_real>'
   AND enabled = true;
```
   Asegurar exactamente 1 fila actualizada; en otro caso revertir/no continuar.
7. Con un cliente de prueba consentido que tenga BSUID activo y sin teléfono, enviar **una** plantilla aprobada desde Inbox, verificar aceptación de Meta, status delivery, un solo registro y celular aún vacío. Control negativo: operador viewer, contacto bloqueado, cuenta ajena, solicitud automática y más de 12 intentos/hora se rechazan. No probar el límite con mensajes reales: usar QA aislado.
8. Verificar en forma auditada los tres casos reportados, sin fusionar ni sobrescribir identidad: confirmar contacto/conversación y, si procede, realizar prueba manual autorizada. Verificar botón de plantillas y que no aparece el error original; si Meta rechaza, preservar código, sin enviar otra plantilla automáticamente.

## Kill-switch y rollback
- **Inmediato, sin redeploy**: `UPDATE public.bsuid_pilot_scopes SET agents_manual_templates_enabled=false WHERE account_id='<account_id_real>' AND phone_number_id='<phone_number_id_real>' AND waba_id='<waba_id_real>';`.
- Si falla la imagen, restaurar la imagen anterior. La columna y función son aditivas, quedan apagadas e inertes; **no** hacer DROP ni restaurar tablas de contactos.
- Si la migración no puede aplicarse o hay discrepancias con el ledger: **detener**, no activar, no desplegar.
- Evidencia: SHA, CI, filas afectadas, health, status de plantilla, sin números/BSUID completos en logs.

## Criterios de cierre
CI de GitHub verde; prueba SQL en aislamiento; despliegue controlado PASS; envío de plantilla manual BSUID verificado; cero cambios en contactos y automatizaciones; rollback probado o documentado. Los errores dashboard `57014` son un incidente de rendimiento independiente y no entran en esta corrección.
