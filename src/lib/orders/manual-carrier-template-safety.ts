/**
 * Manual transport must never reuse a Shalom-specific approved template.
 * Checks only the fixed (not customer-supplied) template text and configured
 * body variables. No change to the Shalom template sender.
 */
export function manualCarrierTemplateHasShalomContent(input: {
  name: string
  bodyText: string
  headerText?: string | null
  fields: readonly unknown[]
}): boolean {
  const explicitShalom = /\bshalom\b/i
  return explicitShalom.test(input.name) ||
    explicitShalom.test(input.bodyText) ||
    explicitShalom.test(input.headerText ?? '') ||
    input.fields.includes('shalom_number') ||
    input.fields.includes('shalom_code')
}
