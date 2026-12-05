import { NonPickupAgeWorkspace } from '@/components/orders/non-pickup/non-pickup-age-workspace'

// Separate QA-only navigation target: preserve the existing AUD-10 screen at
// /logistics-audit/no-pickup. The API remains disabled unless the account gate
// is approved and its migration is registered.
export default function NonPickupAgingPage() {
  return <NonPickupAgeWorkspace />
}
