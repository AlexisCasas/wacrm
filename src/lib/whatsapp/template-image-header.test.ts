import { describe, it, expect, vi, afterEach } from 'vitest';
import { checkTemplateImageHeader, isAccountChatMediaUrl } from './template-image-header';

afterEach(() => vi.unstubAllEnvs());
const U = 'https://s.test/storage/v1/object/public/chat-media/account-A/1-x.jpg';

describe('checkTemplateImageHeader', () => {
  it('non-image headers are never constrained', () => {
    for (const h of [null, undefined, 'text', 'video', 'document'])
      expect(checkTemplateImageHeader({ headerType: h, messageParams: {}, accountId: 'A' })).toEqual({ ok: true });
  });
  it('requires media for image headers', () => {
    expect(checkTemplateImageHeader({ headerType: 'image', messageParams: {}, accountId: 'A' })).toMatchObject({ ok: false, code: 'image_required' });
    expect(checkTemplateImageHeader({ headerType: 'image', messageParams: { headerMediaUrl: '  ' }, accountId: 'A' })).toMatchObject({ code: 'image_required' });
  });
  it('accepts own-account url; refuses other account and query strings', () => {
    vi.stubEnv('NEXT_PUBLIC_SUPABASE_URL', 'https://s.test');
    expect(isAccountChatMediaUrl(U, 'A')).toBe(true);
    expect(isAccountChatMediaUrl(U, 'B')).toBe(false);
    expect(isAccountChatMediaUrl(U + '?x=1', 'A')).toBe(false);
  });
});
