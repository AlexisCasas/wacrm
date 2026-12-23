// Tags that WACRM itself places and removes (tags.system_key, migration 20270219000000). The database skips any other writer; these helpers only
// keep the UI from offering an action that would do nothing.
export type TagSystemKey = 'pickup_offer' | 'pickup_abandon'

export const isSystemTag = (tag: { system_key?: string | null }): boolean => Boolean(tag.system_key)

export const assignableTags = <T extends { system_key?: string | null }>(tags: readonly T[]): T[] => tags.filter((tag) => !isSystemTag(tag))
