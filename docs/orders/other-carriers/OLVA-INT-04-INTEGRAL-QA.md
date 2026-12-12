# OLVA-INT-04 — CI integral, seguridad y navegador

Este incremento ejecuta la rama de integración OLVA-INT-03 en GitHub Actions con datos sintéticos y un Supabase temporal local. El CI general se ejecuta como workflow independiente para el mismo commit.

## Cobertura

- Integridad y secuencia de migraciones, ascendencia de los commits productivo y Olva, replay desde una base temporal y comprobación de privilegios y políticas.
- Regresión Shalom H1, H2 y H3, incluidas pruebas SQL de vouchers, bloqueos concurrentes, circuito persistente, inventario y suites de logística, pagos y seguimiento.
- Prueba en navegador con aplicación, autenticación, Storage y PostgreSQL temporales. Cubre selección manual, boleta, embalaje, finalización, reapertura, lista de pendientes y conservación de la modalidad Shalom predeterminada.
- Seguridad con usuarios comerciales y de otra cuenta para comprobar que las rutas no permiten consultar ni modificar el pedido manual ajeno.
- El envío de plantilla se representa mediante el ledger de base de datos con un resultado sintético. El transporte hacia WhatsApp se comprueba por separado con pruebas simuladas, sin enviar mensajes.

El workflow exporta únicamente credenciales de la instancia temporal de loopback y conserva registros y trazas sintéticas durante siete días. Las escrituras y flags se habilitan solo en el runner. Las pruebas comprueban la URL local antes de crear usuarios o usar el cliente administrativo.

## Condición de cierre

El commit debe tener resultados satisfactorios en CI general y OLVA-INT-04. Cualquier fallo se corrige y vuelve a ejecutar antes de considerar concluido el incremento. El despliegue y cualquier prueba con datos reales corresponden a una etapa posterior.
