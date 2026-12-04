# PERF-04A — Despliegue controlado de rendimiento de bandeja (2026-12-04 UTC)

Versión saneada para publicación: sin volúmenes, rutas, nombres de infraestructura ni datos de producción.

**`PERF04A_DEPLOY = PARTIAL`** — índice 1B y frontend desplegados y QA manual en navegador superado. Queda únicamente el seguimiento de rendimiento en horario operativo y a las 24 horas.

## 1. Release
| Dato | Valor |
|---|---|
| Release | `0ceb530366311ea54ade75bdbe5c5055309959a3` (PR #236, sin merge) |
| Base verificada antes del despliegue | `0e0977d17f5fab02041622feeccd3b3cf7e65c03` |
| Imagen | `wacrm-app:perf03a-0ceb5303`, `sha256:00f30a4987d370530bab059d3a6afb3d8300951840e5fab9b2dc23dd8e57f564`, linux/amd64 |
| Artefacto (CI run 47262950386) | SHA-256 del ZIP `75f051729d09ffde10cf67b890a74e9b7e6f9bd47edaab35d28d5de9b20f7db9` y sumas internas verificadas |
| Manifest | Identificador de imagen, árbol de fuentes y huella de configuración pública coinciden |
| Configuración de ejecución | Sin cambios respecto de la versión anterior |

No se compiló en el servidor, no se hizo merge y no se aplicó la política 1C ni otras migraciones.

## 2. Índice 1B
```sql
create index concurrently idx_conversations_account_last_message_id
  on public.conversations (account_id, last_message_at desc, id);
```
- Un solo intento, fuera de transacción, con `lock_timeout=5s` y `statement_timeout=120s` comprobados en la sesión. Duración inferior a 1 s.
- Índice válido y listo; sin índices inválidos ni esperas de bloqueo tras crearlo.

## 3. QA
### 3.1 Manual en navegador
**PASS**, confirmado por el responsable después del despliegue. Este informe no registra el detalle de los casos ejecutados.

### 3.2 Consultas SQL en producción (solo lectura)
Consultas equivalentes, no las peticiones PostgREST completas; una ejecución por área operativa.

| Consulta | Supervisor | Logística |
|---|---|---|
| Lista (usa el índice 1B) | 88 ms | 700 ms |
| Búsqueda por nombre | 916 ms | 1.087 ms |
| Búsqueda por fragmento de teléfono | 921 ms | 935 ms |
| Búsqueda en último mensaje, sin coincidencias | 1.322 ms | 1.358 ms |
| Abrir hilo | 7 ms | 14 ms |

La media previa de la lista era de unos 4 s. Las búsquedas no usan el índice 1B y no hay medición equivalente anterior.

### 3.3 Observación inmediata
- Ventana corta y de poco tráfico: sin errores 500 en la lista de conversaciones. **No demuestra todavía una mejora de la tasa de error.**
- Recepción de webhooks y tiempos de procesamiento sin cambios apreciables.
- Integraciones y tareas programadas: sin cambios de configuración. No se forzaron consultas ni envíos.
- Escrituras: la proporción de actualizaciones HOT en `conversations` bajó de ~96 % (acumulado) a ~7 % (muestra pequeña), efecto esperado al indexar `last_message_at`. Sin cambio apreciable en el tiempo medio de actualización.

## 4. Incidencias
- Una ráfaga breve de `57014` en consultas de tipo panel (principalmente `/messages`), fuera del alcance de este release y presentes antes.
- Errores 503 aislados en el gateway, uno antes y uno después del cambio. Causa no investigada.
- Subida temporal de la carga del host sin consultas lentas activas en la muestra; causa no demostrada.

## 5. Reversión
No ejecutada. La versión anterior se conserva y la reversión del frontend se ensayó en seco. La del índice es independiente (`drop index concurrently if exists public.idx_conversations_account_last_message_id;`) y requiere aprobación. El procedimiento operativo se conserva fuera del repositorio.

## 6. Pendiente
Seguimiento de rendimiento en horario operativo y a las 24 horas: errores `57014` por tipo de consulta (con volumen de solicitudes), latencia de la lista, proporción HOT, escritura de WAL y carga.

## 7. Limitaciones conocidas (fuera de este release)
Este despliegue no corrige las búsquedas, las consultas del panel sobre `/messages`, `rpc/inbox_conversation_order_states` ni `/contacts`.
