# Fase 3: QA integral aislado y UAT (preparado, no ejecutado)

**Estado (09/12/2026):** no existe un entorno utilizable. La VPS es la productiva y `parity-qa` contiene datos reales. Las pruebas de GitHub Actions
son sintéticas y **no** equivalen a UAT. Crear o contratar el entorno requiere autorización.

## Entorno mínimo

| Requisito | Detalle |
|---|---|
| Equipo separado de producción | 4 vCPU, 8 GB de RAM, 60 GB libres, Docker |
| Stack | Supabase (PostgreSQL 17.6, PostgREST, Auth, Storage) y la imagen candidata de #307 (workflow «F3 candidate artifact») |
| Datos | Solo sintéticos; no se copia ninguna base ni archivo productivo |
| Salida a terceros | Bloqueada: Meta y Shalom simulados; ningún token real |
| Acceso | Un usuario por área: Comercial, Logística, Cobranza, Supervisor y una segunda cuenta |

## Orden

1. Esquema de la línea productiva, datos de prueba y migraciones de Fase 3 (`supabase/ci/f3-rollback-no-backup.sh` cubre el mecanismo, sin copiar bases).
2. Encender los interruptores de Fase 3 **solo en la cuenta de prueba**.
3. Casos de UAT, firmados por la persona de cada área.
4. Apagar, volver a la imagen anterior sobre la base migrada y repetir los casos productivos.

## Casos de UAT

| Área | Caso | Resultado esperado |
|---|---|---|
| Auditorías | Simular y ejecutar AUD-01/03/07/08/10; asignar, resolver, reabrir | Incidencias correctas, historial, sin duplicados |
| No recogidos | D+19, D+20, D+29, D+30; ofertar, derivar, retornar, solucionar | Solo «Atendido/Solucionado» saca de activos |
| Cancelaciones | Solicitar, decidir, ejecutar con aprobador de prueba | Nada se borra ni se devuelve solo |
| Retornos | Retorno de no recogido y de pedido anulado, con evidencia | Ambos llegan a productos recuperados |
| Inventario | Pedido con dos productos y varias piezas; una dañada | Cada pieza se revisa y reserva por separado |
| Reventa | Reservar, proponer con pedido nuevo, reaparece el cliente original | Se bloquea; no existe botón de venta |
| Regresión | Inbox, «Pago pendiente», pagos y vouchers, embalaje, Shalom, Olva, FLOW-01 | Igual que en producción, con Fase 3 apagada y encendida |

## Criterio de salida

Todos los casos con resultado y firmante; cero defectos críticos o altos; ninguna llamada externa real.
