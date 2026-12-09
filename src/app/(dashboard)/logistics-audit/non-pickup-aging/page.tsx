import { NonPickupAgeWorkspace } from '@/components/orders/non-pickup/non-pickup-age-workspace'

// D+20 / D+30 follow-up, separate from the AUD-10 incident screen at /logistics-audit/no-pickup.
// The API refuses every account until its non_pickup_case_settings switch is turned on.
export default function NonPickupAgingPage() {
  return <NonPickupAgeWorkspace />
}
