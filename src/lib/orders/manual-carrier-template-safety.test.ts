import { describe, expect, it } from 'vitest'
import { manualCarrierTemplateHasShalomContent } from './manual-carrier-template-safety'

describe('manual carrier template safety', () => {
  it('accepts a generic approved packaging text and carrier-neutral variables', () => {
    expect(manualCarrierTemplateHasShalomContent({
      name: 'embalaje_confirmado',
      bodyText: 'Su pedido {{1}} ya se encuentra en embalaje.',
      headerText: 'Envío de pedido',
      fields: ['customer_name', 'product'],
    })).toBe(false)
  })

  it.each([
    { name: 'embalaje_shalom', bodyText: 'Pedido listo', fields: [] },
    { name: 'embalaje_general', bodyText: 'Su envío por Shalom está listo', fields: [] },
    { name: 'embalaje_general', bodyText: 'Pedido listo', headerText: 'Guía SHALOM', fields: [] },
    { name: 'embalaje_general', bodyText: 'Pedido listo', fields: ['shalom_number'] },
    { name: 'embalaje_general', bodyText: 'Pedido listo', fields: ['shalom_code'] },
  ])('rejects Shalom-specific text or variables: %o', (row) => {
    expect(manualCarrierTemplateHasShalomContent(row)).toBe(true)
  })
})
