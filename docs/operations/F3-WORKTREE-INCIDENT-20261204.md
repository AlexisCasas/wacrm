# Incidente de proceso — escritura accidental en un worktree preexistente (2026-12-04)

**Qué pasó.** Al preparar la rama de F3-02A aislada, `git worktree add … /opt/apps/wacrm-f3-02a` falló porque la ruta ya existía: era el worktree de la rama antigua `feat/f3-02a-shalom-no-pickup` (PR #194, `6e75e10b`), no creado en esta sesión. El comando siguiente, encadenado, escribió allí 5 archivos; 2 eran rastreados (`supabase/migrations/20261211000000_shalom_no_pickup_detection.sql`, `src/lib/orders/shalom/no-pickup-contract.test.ts`) y 3 idénticos al original.

**Qué se hizo.** `git checkout --` de los 2 archivos modificados; `git status` quedó limpio. El trabajo se rehízo en un worktree nuevo (`/opt/apps/wacrm-f3-02a-isolated`, PR #251).

**Qué no se puede descartar.** Si ese worktree tenía cambios sin commit en esos 2 archivos antes del incidente, se perdieron: no se comprobó el estado previo. No se hizo commit, push ni stash allí.

**Medidas.** Ya no se opera sobre `/opt/apps/wacrm-f3-02a`. Antes de escribir en cualquier ruta de worktree: comprobar que `git worktree add` terminó con éxito (no encadenar con `&&` ausente) y usar rutas con sufijo propio. Sin impacto en producción, VPS, datos, Shalom ni GitHub.
