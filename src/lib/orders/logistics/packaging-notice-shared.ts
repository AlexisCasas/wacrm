// Shared by the server and the screen of "Embalaje" (no server-only imports here).

/** WhatsApp's own ceiling for an image. */
export const PACKAGING_PHOTO_MAX_BYTES = 5 * 1024 * 1024
export const PACKAGING_PHOTO_ACCEPT = 'image/jpeg,image/png'

export type PackagingNoticeAttemptState =
  | 'sending'
  | 'accepted' // Meta took it; delivery not confirmed yet
  | 'delivered'
  | 'confirmed_by_person'
  | 'failed' // never accepted
  | 'not_delivered' // accepted, then Meta reported it failed
  | 'uncertain'

export interface PackagingNoticeAttempt {
  id: string
  attempt: number
  state: PackagingNoticeAttemptState
  error_code: string | null
  actor_name: string
  resolved_by_name: string | null
  created_at: string
}

export type PackagingNoticeView =
  | { visible: false }
  | {
      visible: true
      /** Why nothing new may be uploaded or sent (voucher_required, order_cancelled, feature_paused), or null. */
      refusal: string | null
      /** Why it cannot be sent right now (window_closed: the customer has not written for 24 hours), or null. */
      send_problem: string | null
      can_upload: boolean
      can_send: boolean
      photo: { url: string | null; uploaded_by_name: string; created_at: string } | null
      attempts: PackagingNoticeAttempt[]
    }
