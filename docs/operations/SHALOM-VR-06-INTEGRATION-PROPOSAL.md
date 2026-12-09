# SHALOM-VR: propuesta de integración (NO EJECUTADA)

Preparada el 2026-12-09 tras QA-03. No autoriza merge, migraciones ni despliegue.

## Estado de producción observado (solo lectura)

- Aplicación `wacrm-app:flow01-late-reply-67144829424d`. Sin variables `WACRM_SHALOM_VOUCHER_*`.
- No hay objetos de SHALOM-VR en la base.
- Las 4 funciones que VR redefine coinciden con el repositorio: `correct_order_payment`, `order_payments_check_evidence`, `order_logistics_guard`, `order_voucher_notice_sent`.
- `order_logistics_settings` y otras tablas de logística son de `supabase_admin`; `postgres` no puede alterarlas.
- No se encontró tabla de registro de migraciones: lo aplicado se verifica por objetos y se anota a mano.

## 1. Integrar (requiere autorización)

1. Confirmar que producción sigue en `67144829`; si cambió, incorporarla y repetir el workflow.
2. Crear una rama limpia desde el commit de producción y traer de la rama QA solo: `src/`, `messages/`, `supabase/migrations/20270115000000`-`000010`, `supabase/ci/shalom-voucher-replacement-*.sql`, `supabase/release/migration-manifest.json` y los documentos.
3. Abrir un PR nuevo en borrador contra la línea de producción. El PR #309 no contiene VR-07 a VR-13 y no debe integrarse solo.
4. CI completa sobre ese SHA e imagen candidata.

## 2. Desplegar (requiere otra autorización)

1. Respaldo de la base reciente y verificado.
2. Escribir y probar el SQL de reversión de las 4 funciones (pendiente; ver abajo).
3. En horario de poco tráfico, las 11 migraciones en **una sola transacción** como `supabase_admin`:

```bash
cat supabase/migrations/202701150000*.sql | docker exec -i -e PGOPTIONS='-c lock_timeout=5s' supabase-db psql -U supabase_admin -d postgres -X -v ON_ERROR_STOP=1 -1 -f -
```

4. `NOTIFY pgrst, 'reload schema'`; comprobar propietarios, permisos y los 5 objetos de tabla nuevos.
5. Verificar que corregir un pago funciona antes de seguir.
6. Desplegar la imagen con las 4 variables apagadas y los 2 indicadores de cuenta apagados.
7. Activación: decisión aparte, una cuenta, por pasos (vista previa → escritura → activación → cambio de destino), observando el primer reemplazo real.

## Reversión

- **Antes del primer reemplazo:** apagar variables e indicadores y volver a la imagen anterior. El código de producción funciona sobre el esquema nuevo (0 regresiones en QA). Si hubiera que revertir funciones, las originales están en `20261204000019`, `20261227000000` y `20261207000002`.
- **Después del primer reemplazo:** apagar variables e indicadores y conservar el esquema. No restaurar las funciones de Pagos: V2/V3 volverían a servir como comprobante.
