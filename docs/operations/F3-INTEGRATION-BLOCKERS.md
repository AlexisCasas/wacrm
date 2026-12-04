# Fase 3 · Bloqueos concretos para completar y desplegar (evaluación de integración, 2026-12-04)

**Estado: análisis. No se ha aplicado, desplegado ni modificado nada en producción.** Hechos tomados de git (`origin/qa/f3-cumulative3-20261204` frente a la línea de producción `olva-759305fb`) y de los documentos de cada incremento. Lo que no se ha medido está marcado.

## 1. Bloqueos de migración (concretos)

### B1 · Orden de versiones frente a lo ya aplicado en producción — BLOQUEA el despliegue tal cual
- La línea de producción (`759305fb`) ya tiene aplicadas versiones hasta `20261222000017` (Olva, borradores de comprobantes, circuito Shalom, otros transportistas: `20261219…` a `20261222000017`, 21 archivos).
- Las 13 migraciones de Fase 3 son `20261208000000` … `20261218000000`: **más antiguas** que lo ya aplicado. Un `supabase db push` normal rechaza o se niega a aplicar migraciones anteriores a la última aplicada salvo opción explícita para incluir las antiguas; renumerarlas cambia nombre, `sha256` del manifest y dependencias de 13 archivos.
- Decisión técnica necesaria (no es una decisión de negocio): **(a)** aplicar con la opción explícita de incluir las anteriores y un orden de manifest revisado, o **(b)** renumerar a versiones posteriores a `20261222000017` y regenerar manifest/sha. Recomendación: (b) en una rama aparte, porque deja el historial lineal y evita depender de una bandera; cualquiera de las dos necesita su propio kit de despliegue y reversión.
- Verificado: todas las dependencias (`depends_on`) externas a Fase 3 **existen** en la línea de producción.

### B2 · Cero solapamiento de objetos de base de datos con la línea de producción — NO bloquea
- Consultando las definiciones: **ninguna función redefinida y ninguna tabla alterada** en común entre las migraciones `20261208…218` y las `20261219…222017`. La integración a nivel SQL es aditiva.

### B3 · Solapamiento de código y de archivos compartidos — BLOQUEA la fusión hasta resolverlo
Archivos que ambas líneas modifican desde su base común (`1719cfd0`): `src/lib/orders/logistics/review.ts`, `review.test.ts`, `messages/en.json`, `messages/es.json`, `.github/workflows/migrations.yml`, `.github/workflows/ci.yml`, `.github/workflows/f3-minimal-audit-integration.yml`, `supabase/release/migration-manifest.json`. Hay que fusionar a mano (unión de entradas), igual que se hizo entre los acumulativos, y **ejecutar toda la regresión de ambas líneas sobre el resultado**. No medido: cuántos conflictos reales aparecen.

### B4 · Índices `CONCURRENTLY` (`20261210000001`) — procedimiento listo, sin aplicar
Hay que aplicarlo sin transacción y verificar `indisvalid`. Documentado en `F3-CONCURRENT-INDEXES-PROCEDURE.md`. Pendiente: tamaños reales (medición de solo lectura sin autorizar) y elegir el método de aplicación: debe ser uno que no envuelva el archivo en una transacción (no verificado cuál usa el procedimiento de despliegue vigente).

### B5 · `notifications`: `NOT VALID` + `VALIDATE` (`20261212000000/1`) — sin medir
No medidos: filas de `notifications` y duración del bloqueo breve de `DROP/ADD CONSTRAINT` en producción. Consultas preparadas en `supabase/ops/f3-readonly-measurements.sql`.

### B6 · Backfill y trigger de F3-02A — sin medir en producción
Tamaño del backfill de `order_shipment_arrivals` y coste real del trigger de Shalom: solo existe la cota sintética de CI (`F3-SHALOM-TRIGGER-IMPACT-MEASUREMENT.md`). Producción no se ha tocado.

### B7 · Sin QA en la VPS
La VPS no está certificada como QA aislado (ver `F3-VPS-QA-CERTIFICATION-AUDIT.md`): no hay evidencia de separación de red, base de datos, Auth, Storage ni variables. Todo lo verificado hasta ahora es CI desechable (`#255`, `#256`, `#257`, `#258`; `#260` en curso).

### B8 · Backup y procedimiento de despliegue
Falta un backup fresco verificado y un kit de despliegue/reversión propio para el conjunto de Fase 3. La autorización de despliegue no existe.

## 2. Decisiones de negocio pendientes (no se inventan)

| Decisión | Pregunta | Qué bloquea | Estado |
|---|---|---|---|
| **D03** | Anticipo: devolver total o parcial, aplicar a otra compra o retener; quién registra y autoriza | F3-03B (resolución de solicitudes de cancelación tardía), cualquier devolución | pendiente |
| **D04** | Recuperación física o reventa en destino; qué evidencia hace falta | F3-04B (reserva) y F3-04C (reventa efectiva) | pendiente |
| **D05** | Quién solicita, verifica y aprueba (Comercial, Logística, Supervisor); excepciones y límites | F3-03B, F3-04B/C, y los **permisos definitivos** del descarte de candidatos | pendiente |
| **D13** | Quién asume flete, retorno y almacenaje | F3-04B/C | pendiente |

Cómo afectan a lo ya construido:
- **Lo que está hecho NO depende de ellas:** detección (F3-01B), no-pickup (F3-02A/B), solicitud de cancelación tardía (F3-03A), identificación y descarte de candidatos (F3-04A y su UI), guardas de pedidos cancelados (F3-05B). Ninguna resuelve dinero, reserva ni reventa.
- **Permisos del descarte:** hoy `logistics` y `supervisor` (las áreas que la base de datos ya deja actuar sobre incidencias) y detrás de `RECOVERY_CANDIDATES_DISMISS_ENABLED`, apagada por defecto y **no activada en ningún entorno**. Es una decisión provisional del dueño del producto del 2026-12-04, no la resolución de D05; D05 puede cambiarla.
- **No se implementa:** reserva, reventa, devolución, autorización ni automatismos (F3-03B, F3-04B, F3-04C). Tampoco hay control de inventario en el sistema, requisito además de las decisiones.
- Para completar Fase 3 completa hacen falta D03, D04, D05 y D13 **y** un control de inventario; para **desplegar lo que ya existe** (todo apagado por defecto) no hacen falta, pero sí B1, B3, B4–B8.

## 3. Orden propuesto de trabajo (sin ejecutar nada de producción)

1. Resolver B1 (decidir renumerar o incluir antiguas) y B3 (fusión de líneas) en una rama QA nueva; regresión completa de ambas líneas en CI desechable.
2. Autorización específica para las mediciones de solo lectura (B4–B6) y para la auditoría de la VPS (B7); o decidir que Fase 3 se despliega sin QA en la VPS usando solo la evidencia de CI.
3. Backup fresco, kit de despliegue y reversión, y autorización explícita de despliegue (B8).
4. Mantener D03, D04, D05 y D13 como decisiones de Keyler; no iniciar F3-03B ni F3-04B/C hasta entonces.
