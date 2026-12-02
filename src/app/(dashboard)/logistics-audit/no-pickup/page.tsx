import { IncidentsWorkspace } from '@/components/orders/incidents/incidents-workspace'

// F3-UI-03: existing account-gated AUD-10 inbox; no new detector or notifications.
export default function NoPickupReviewPage() {
  return <IncidentsWorkspace initialType="AUD-10" />
}
