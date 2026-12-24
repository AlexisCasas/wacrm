import { describe, expect, it, vi } from 'vitest';
import type { SupabaseClient } from '@supabase/supabase-js';

import { assertLogisticsCanManageContactTags } from './tag-access';

type R = { data: unknown; error: unknown };

function fakeDb(profile: R, conversation: R = { data: null, error: null }, access: R = { data: true, error: null }) {
  const calls: string[] = [];
  const db = {
    rpc: vi.fn(() => Promise.resolve(access)),
    from: vi.fn((table: string) => {
      calls.push(table);
      const result = table === 'profiles' ? profile : conversation;
      const b: Record<string, unknown> = {};
      for (const m of ['select', 'eq', 'limit']) b[m] = () => b;
      b.maybeSingle = () => Promise.resolve(result);
      return b;
    }),
  };
  return { db: db as unknown as SupabaseClient, calls };
}

const input = { userId: 'u1', accountId: 'a1', contactId: 'c1' };

describe('assertLogisticsCanManageContactTags', () => {
  it.each(['commercial', 'supervisor', null])(
    'does nothing (no conversation query) for operational_role=%s',
    async (role) => {
      const { db, calls } = fakeDb({ data: { operational_role: role }, error: null });
      await expect(assertLogisticsCanManageContactTags(db, input)).resolves.toBeUndefined();
      expect(calls).toEqual(['profiles']);
    }
  );

  it('allows logistics when an RLS-visible conversation of the contact exists', async () => {
    const { db, calls } = fakeDb(
      { data: { operational_role: 'logistics' }, error: null },
      { data: { id: 'conv-1' }, error: null }
    );
    await expect(assertLogisticsCanManageContactTags(db, input)).resolves.toBeUndefined();
    expect(calls).toEqual(['profiles', 'conversations']);
  });

  it('rejects logistics (404) when no authorized conversation is visible', async () => {
    const { db } = fakeDb({ data: { operational_role: 'logistics' }, error: null });
    await expect(assertLogisticsCanManageContactTags(db, input)).rejects.toMatchObject({
      status: 404,
    });
  });

  it('rejects logistics (404) when the chat is only readable because of a live call', async () => {
    const { db } = fakeDb(
      { data: { operational_role: 'logistics' }, error: null },
      { data: { id: 'conv-1' }, error: null },
      { data: false, error: null }
    );
    await expect(assertLogisticsCanManageContactTags(db, input)).rejects.toMatchObject({ status: 404 });
  });

  it('fails closed (500) if the profile or conversation read errors', async () => {
    const a = fakeDb({ data: null, error: { message: 'x' } });
    await expect(assertLogisticsCanManageContactTags(a.db, input)).rejects.toMatchObject({ status: 500 });
    const b = fakeDb(
      { data: { operational_role: 'logistics' }, error: null },
      { data: null, error: { message: 'x' } }
    );
    await expect(assertLogisticsCanManageContactTags(b.db, input)).rejects.toMatchObject({ status: 500 });
  });
});
