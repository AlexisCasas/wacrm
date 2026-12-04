// Public flags are embedded at build time. Server write flags remain independent.
export function isManualPackagingQaVisible(): boolean {
  return (process.env.NEXT_PUBLIC_WACRM_MANUAL_CARRIER_ENABLED === "true" &&
    process.env.NEXT_PUBLIC_WACRM_MANUAL_CARRIER_PACKAGING_ENABLED === "true") ||
    (process.env.NEXT_PUBLIC_WACRM_MANUAL_CARRIER_UI_PREVIEW === "true" &&
     process.env.NEXT_PUBLIC_WACRM_MANUAL_CARRIER_QA_PACKAGING === "true");
}
export function isManualStatusQaVisible(): boolean {
  return (process.env.NEXT_PUBLIC_WACRM_MANUAL_CARRIER_ENABLED === "true" &&
    process.env.NEXT_PUBLIC_WACRM_MANUAL_CARRIER_STATUS_ENABLED === "true") ||
    (process.env.NEXT_PUBLIC_WACRM_MANUAL_CARRIER_UI_PREVIEW === "true" &&
     process.env.NEXT_PUBLIC_WACRM_MANUAL_CARRIER_QA_STATUS === "true");
}
