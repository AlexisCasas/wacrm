# TPL-IMG-05 — Release controlado de fotografías en plantillas
Fecha: 2026-12-13. PR #345, base main 4813dbe0a0a85355f5262acf3c44ecef5c23cba7.

## Evidencia previa
- TPL-IMG-01: 7/7 workflows PASS (128e7a89).
- TPL-IMG-02: 8/8 workflows PASS (984ea821).
- TPL-IMG-03: 8/8 workflows PASS (c3a8f937).
- TPL-IMG-04: 9/9 workflows PASS en c19e5bbed0b98f2b8e307f4744b7758c6f8f1d6a, incluyendo Playwright run 49073785557 (job 150953076889), aplicación real y Supabase desechable, Meta simulado. No envíos reales.
- Última revisión productiva auditada: d539d940c3b516348fa1756959dfaba76d5cacd7; candidata probada descendiente (24 commits adelante, 0 detrás). No es verificación actual de VPS.

## TPL-IMG-05A — Build GitHub
Workflow tpl-img-05-candidate-artifact.yml. Solo permite cambios de workflow y este documento respecto a la aplicación aprobada; exige ancestros, preservación F3, fingerprint de configuración pública, nueve flags explícitos, runtime Node 24, linux/amd64, smoke offline y checksums. Artefacto tpl-img-05-candidate-<SHA>, retención 7 días. No push de registro ni acceso a producción. Todos los checks del SHA final y el artefacto deben estar en PASS antes del preflight.

## TPL-IMG-05B — Preflight VPS (Claude Code, solo lectura)
1. Identificar imagen realmente activa, revisión, árbol, digest, salud, reinicios, upstream Caddy y ruta HTTPS. Verificar que la revisión activa es ancestro del candidato exacto. Si producción avanzó o hay código no integrado, bloquear.
2. Descargar artefacto desde la ejecución aprobada usando credenciales existentes sin imprimirlas. Verificar SHA256SUMS, SOURCE_SHA, SOURCE_TREE, APPROVED_APP_SHA, IMAGE_ID, PLATFORM y fingerprint público. Contrastar configuración y flags efectivos del despliegue activo sin imprimir valores sensibles.
3. Comparar ledger real de migraciones con el candidato y la versión activa; TPL-IMG no agrega migraciones. Si falta cualquier migración ajena necesaria, bloquear y reportar; no aplicarla.
4. Revisar capacidad de disco, imagen anterior disponible para rollback, salud de servicios, llamadas activas y operaciones críticas. Usar el procedimiento blue/green ya validado en la VPS, preservando alias, volúmenes y configuración.
5. Emitir TPL_IMG_05_PREFLIGHT=PASS/PARTIAL/BLOCKED. No desplegar todavía ni enviar mensajes; solicitar autorización explícita.

## TPL-IMG-05C — Despliegue y QA (tras autorización)
Cargar imagen verificada, confirmar identidad y desplegar con procedimiento existente. Conservar imagen anterior, sin migraciones ni cambios de flags, reinicios de otros servicios o backup adicional. Verificar salud interna y pública, upstream, versión, logs y reinicios. Revertir a imagen previa si falla una compuerta. No reintentar envíos ambiguos. Prueba manual autorizada con contacto de prueba: foto requerida, un solo envío, imagen y texto visibles, recarga, visor, zoom y descarga; comprobar desde Comercial y Logística. No recuperar fotografías antiguas ni asociar por fecha. Emitir TPL_IMG_05_DEPLOY=PASS/PARTIAL/BLOCKED y distinguir QA real pendiente de PASS técnico.

## Límites
No merge ni despliegue desde GitHub. El preflight debe reconfirmar producción actual. Solo nuevas referencias persistidas (o referencias históricas ya válidas); no reconstrucción de fotos antiguas. Meta real no probado por CI.
