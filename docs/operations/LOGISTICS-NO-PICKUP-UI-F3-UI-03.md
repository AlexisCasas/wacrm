# F3-UI-03 — Revisión de incidencias de no recojo (AUD-10)

## Alcance
Vista `/logistics-audit/no-pickup` que reutiliza el servicio, rutas y bandeja existentes de incidencias logísticas. La consulta queda filtrada a `AUD-10` y limpiar filtros no cambia ese tipo. Enlace desde Auditoría logística y retorno a la lista general.

## Seguridad y comportamiento
- Reutiliza `/api/orders/incidents`, sus permisos de cuenta y usuario de sesión, RLS, rol y área logística/supervisión y switches. La vista no amplía permisos.
- No incluye rutas API nuevas, SQL nuevo, cron, detectores ni eventos de mensajería. No ejecuta `run_shalom_no_pickup_detection` ni envía avisos.
- El listado solo muestra incidencias AUD-10 **ya existentes**. No ver casos no implica que no existan pedidos sin recoger.
- El detalle reutiliza las acciones de auditoría existentes (asignar, tomar, resolver y evidencia) solo cuando el servidor autoriza; esta vista no incorpora acciones adicionales ni inicia ninguna al abrirse.
- La pantalla no habilita ni cambia los interruptores apagados.

## Validación
- Tests del componente: filtro AUD-10 desde la entrada, enlace de retorno, ninguna escritura al listar, limpiar filtros conserva AUD-10.
- Pendiente validar CI del SHA exacto y QA visual con Logística, Supervisor, Comercial y otra cuenta en un entorno aislado.
- PR DRAFT sin merge ni despliegue hasta aprobación explícita.

## Fuera de alcance
Evaluación directa de pedidos aún sin incidencia, automatismos D+16, alertas adicionales D+20, cron, WhatsApp, aprobaciones de Keyler, reventa y ajustes de reglas de negocio.
