import { AdvancesWorkspace } from '@/components/orders/advances/advances-workspace'
import { PhaseThreeNav } from '@/components/orders/incidents/phase-three-nav'

// D03 / D05: decisions about the customer's advance. The API refuses every account until its order_advance_settings switch is on.
export default function AdvancesPage() {
  return (
    <div className="space-y-4">
      <PhaseThreeNav active="advances" />
      <AdvancesWorkspace />
    </div>
  )
}
