// Browser preview-only gates. Neither gate enables the corresponding server
// mutation endpoint. Both are OFF whenever a variable is missing.
export function isManualPackagingQaVisible(): boolean {
  return process.env.NEXT_PUBLIC_WACRM_MANUAL_CARRIER_UI_PREVIEW === "true" &&
    process.env.NEXT_PUBLIC_WACRM_MANUAL_CARRIER_QA_PACKAGING === "true";
}
export function isManualStatusQaVisible(): boolean {
  return process.env.NEXT_PUBLIC_WACRM_MANUAL_CARRIER_UI_PREVIEW === "true" &&
    process.env.NEXT_PUBLIC_WACRM_MANUAL_CARRIER_QA_STATUS === "true";
}
