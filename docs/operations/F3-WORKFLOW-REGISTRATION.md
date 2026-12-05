# F3 - Registro aislado del workflow de imagen candidata

**Estado: PR propuesto. NO-GO para fusionar, construir o desplegar sin autorizacion independiente.**

## Razon

El PR #277 (`qa/f3-artifact-prep-20261205`) ya contiene el codigo Fase 3 integrado y un workflow manual, pero el workflow aun no esta registrado en la rama por defecto `main`. Por ello un `workflow_dispatch` normal no esta garantizado. Registrar el workflow mediante este PR **solo agrega un archivo GitHub Actions a main**: no lleva Fase 3, Olva ni migraciones a main.

## Condiciones del cambio

- PR de registro con base `main`; modifica unicamente `.github/workflows/f3-registered-candidate-image.yml` y este documento.
- En PR ejecuta **solo el contrato**; nunca construye imagen por el evento de PR.
- Tras revision y autorizacion de merge de **este PR de infraestructura solamente**, y solo entonces, se podra hacer despacho manual desde `main` indicando un SHA completo.
- La ejecucion verifica que ese SHA corresponde al HEAD exacto de `qa/f3-artifact-prep-20261205`, y que contiene `75453483abd269bfa8182a278dd933779eb1f514`. Si la rama se movio o no coincide, STOP.
- Antes del build exige `WACRM_F3_APPROVED_PUBLIC_BUILD_CONFIG_SHA256`, comprobada con una **huella construida de los 4 NEXT_PUBLIC generales y las 7 banderas manual-carrier**. Valor de esta variable: debe calcularse desde la configuracion real y aprobada por operador sin exponer claves. No inferir valores de GitHub ni adoptar valores `false` por defecto.
- Las configuraciones publicas necesarias `WACRM_NEXT_PUBLIC_*` deben estar disponibles en Variables/Secrets de GitHub Actions; si faltan, STOP. Nunca registrar secretos productivos de servidor.
- Salida: `image.tar.gz`, `manifest.txt`, `SHA256SUMS` como artefacto de Actions, retencion 7 dias. Sin registro de contenedor, sin SSH, VPS, docker load ni SQL.
- Antes de emplear la imagen, el operador valida el artefacto con `scripts/qa/f3-verify-candidate-artifact.sh` del **mismo SHA de la aplicacion**. El verificador no certifica el contenido del binario ni la paridad productiva por si solo.

## Autorizaciones separadas

1. **Merge limitado de este workflow + documento a main:** permite registrar la accion; no autoriza ningun build ni fusion de #277.
2. **Build manual del SHA aprobado:** requiere checks verdes, configuracion verificada con imagen productiva y huella aprobada. Un artefacto construido no autoriza VPS.
3. **Preflight, backup, migraciones, carga de imagen, cutover y rollback:** requieren autorizacion operativa separada conforme a `F3-RELEASE-GO-NOGO-20261205.md` del PR #277. Los indices `CREATE INDEX CONCURRENTLY` nunca dentro de una transaccion.
4. No desplegar F3-03B/F3-04B/F3-04C (D03/D04/D05/D13 e inventario siguen pendientes), ni activar automaticamente flags de F3.

**STOP** si el PR de registro contiene cambios funcionales o si faltan requisitos de seguridad. Produccion NO-GO.
