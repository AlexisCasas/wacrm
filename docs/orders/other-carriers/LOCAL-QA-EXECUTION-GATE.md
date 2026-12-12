# WACRM — Otras agencias — QA local de código: primera puerta

## Estado
Se publicó un script seguro en GitHub, **NO ejecutado**. En el entorno de revisión actual no se dispone del repositorio clonado ni de Docker/PostgreSQL; no se ha accedido ni modificado producción.

## Preparación en el equipo local autorizado
1. Tener copia local de la rama `feat/other-carriers-manual-foundation-20261202`, sin cambios sin guardar.
2. Usar dependencias ya instaladas (`node_modules`). El script **no** ejecuta `npm install`, migraciones, Docker, peticiones a WhatsApp o deploys.
3. Revisar variables de entorno: no conectar a Supabase ni proveedores productivos durante QA. En esta etapa solamente se realizan comprobaciones estáticas y tests puros.
4. Desde la raíz del repositorio ejecutar: `bash scripts/qa-other-carriers-static-local.sh`
5. Guardar salida, commit SHA, versión de Node y resultado PASS/FAIL para seguimiento. Si falla, detenerse y corregir antes de continuar.

## Qué verifica el script
- Rama exacta, árbol de trabajo limpio, Node/npm y dependencias presentes.
- Apaga todos los flags de escritura manual en el proceso.
- `npm run typecheck`.
- ESLint dirigido a los nuevos servicios y componentes del flujo manual y archivos del drawer editados.
- Tres tests puros de modalidad, configuración y gate UI.
- No llama PostgreSQL, no simula envíos ni realiza pruebas funcionales; el PASS de esta fase **no** implica aprobación del release.

## Segunda puerta aún sin ejecutar
- Preparar Supabase/PostgreSQL/Storage/Auth completamente locales y aislados, con datos y contactos sintéticos.
- Aplicar las migraciones nuevas en secuencia y examinar dependencias/restricciones/RLS.
- Probar el envío simulado, indeterminados, permisos por perfil, reintentos y concurrencia.
- Verificar UX manual con preview y sin preview; prueba de regresión Shalom en los mismos escenarios antes/después.
- Resolver los fallos, integrar el filtro visible y las acciones manuales solo tras pruebas satisfactorias.
- No activar producción ni desplegar sin autorización explícita.

## Condiciones permanentes
Shalom es el modo predeterminado; no modificar OCR, vouchers, pagos, guías, sincronizador ni reglas del embalaje existentes. Boleta logística manual no valida pagos. La API manual y el selector de escritura deben continuar deshabilitados.
