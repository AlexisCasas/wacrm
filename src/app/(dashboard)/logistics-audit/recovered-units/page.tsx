import { PhaseThreeNav } from '@/components/orders/incidents/phase-three-nav'
import { RecoveredUnitsWorkspace } from '@/components/orders/recovered-units/recovered-units-workspace'

// D04: returned products. The API refuses every account until its non_pickup_unit_settings switch is on.
export default function RecoveredUnitsPage() {
  return (
    <div className="space-y-4">
      <PhaseThreeNav active="recovered-units" />
      <RecoveredUnitsWorkspace />
    </div>
  )
}
