# WACRM — Auditoría estática y correcciones pre-QA local

**Estado:** revisión por lectura de archivos de GitHub. NO equivale a compilación, PostgreSQL local o regresión PASS.

## Correcciones publicadas
1. En `src/lib/orders/manual-packaging-send.ts` se configuró `markConversationRead:false` exclusivamente en el envío operativo de embalaje **MANUAL**. El servicio compartido `sendMessageToConversation` y el flujo Shalom no se editaron. El envío automático no debe convertir un chat no leído en leído.
2. En `src/lib/orders/manual-packaging-template.ts` se igualaron los casts de las filas Supabase hacia `toOrder` al patrón de la función Shalom existente (`as unknown as`). Es una corrección de compatibilidad de tipos; no altera el cálculo de saldo ni las variables de plantilla.

## Evidencia y límites
- Confirmado mediante lectura que `src/lib/whatsapp/send-message.ts` acepta `markConversationRead?:boolean`; su comentario indica que el valor predeterminado es true para `manual_reply`. Nuestra llamada MANUAL debe pasar false explícitamente.
- No hay cambio en el archivo `send-message.ts`.
- Se inspeccionó el esquema `operational_role_enum` del RPC existente para comprobar que la referencia al tipo en la nueva función manual de reapertura utiliza un tipo ya referenciado por Shalom.
- GitHub Actions para la rama devolvió 0 ejecuciones al momento de la consulta. Sin CI PASS.

## Casos de QA local requeridos
- Envío de embalaje Manual (Meta simulado): la conversación conserva exactamente su marcador no leído anterior, tanto en éxito como en error.
- El envío se registra una sola vez con request_key; timeout o error de base no causa reenvío.
- Un pedido Shalom no usa la ruta manual y conserva el comportamiento anterior.
- Compilación TypeScript, lint, tests, migraciones 00000..00012 y pruebas SQL/RLS en infraestructura local aislada.
- Comprobar políticas de envío, encabezados de plantillas multimedia, estado Procesado, reapertura supervisora y pendientes manuales.
- Validar interfaz tanto con `NEXT_PUBLIC_WACRM_MANUAL_CARRIER_UI_PREVIEW` OFF como ON con datos sintéticos.

**NO-GO** para desplegar o habilitar funciones. Nada en GitHub justifica por sí solo un cambio de producción.
