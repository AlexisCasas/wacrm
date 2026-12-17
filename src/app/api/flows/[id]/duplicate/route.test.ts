import { beforeEach, describe, expect, it, vi } from 'vitest';

// FLOW-DUP-01 route contract. The duplication itself (graph copy, naming, atomicity, account
// isolation in SQL) is proven against a real database by supabase/ci/flow-dup-01-test.sql;
// this suite proves what the ROUTE is responsible for: role, session-derived account,
// ownership check, id validation, error mapping, and that it never writes anything itself.

const FLOW = '11111111-1111-4111-8111-111111111111';
const COPY = '22222222-2222-4222-8222-222222222222';

const mocks = vi.hoisted(() => ({
  requireRole: vi.fn(),
  ownedFlow: vi.fn(),
  rpc: vi.fn(),
  adminSingle: vi.fn(),
  adminEqs: [] as Array<[string, unknown]>,
  writes: vi.fn(),
}));

vi.mock('@/lib/auth/account', () => ({
  requireRole: mocks.requireRole,
  toErrorResponse: (error: { status?: number; message?: string }) =>
    Response.json(
      { error: error.message ?? 'Unauthorized' },
      { status: error.status ?? 403 }
    ),
}));

vi.mock('@/lib/flows/admin-client', () => ({
  supabaseAdmin: () => ({
    rpc: mocks.rpc,
    from: () => {
      const b: Record<string, unknown> = {};
      b.select = () => b;
      b.eq = (column: string, value: unknown) => {
        mocks.adminEqs.push([column, value]);
        return b;
      };
      b.maybeSingle = mocks.adminSingle;
      b.insert = mocks.writes;
      b.update = mocks.writes;
      b.delete = mocks.writes;
      return b;
    },
  }),
}));

import { POST } from './route';

function call(id = FLOW) {
  return POST(
    new Request(`https://example.test/api/flows/${id}/duplicate`, {
      method: 'POST',
    }),
    {
      params: Promise.resolve({ id }),
    }
  );
}

describe('POST /api/flows/[id]/duplicate', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    mocks.adminEqs.length = 0;
    mocks.requireRole.mockResolvedValue({
      accountId: 'account-1',
      userId: 'user-1',
      supabase: {
        from: () => ({
          select: () => ({ eq: () => ({ maybeSingle: mocks.ownedFlow }) }),
        }),
      },
    });
    mocks.ownedFlow.mockResolvedValue({ data: { id: FLOW }, error: null });
    mocks.rpc.mockResolvedValue({
      data: [{ flow_id: COPY, flow_name: 'Copia de A' }],
      error: null,
    });
    mocks.adminSingle.mockResolvedValue({
      data: {
        id: COPY,
        name: 'Copia de A',
        status: 'draft',
        account_id: 'account-1',
      },
      error: null,
    });
  });

  it('requires the agent role and does nothing for a caller who lacks it', async () => {
    mocks.requireRole.mockRejectedValue({
      status: 403,
      message: "requires the 'agent' role",
    });
    const response = await call();
    expect(mocks.requireRole).toHaveBeenCalledWith('agent');
    expect(response.status).toBe(403);
    expect(mocks.rpc).not.toHaveBeenCalled();
  });

  it('answers 401 for an unauthenticated caller without touching the database', async () => {
    mocks.requireRole.mockRejectedValue({
      status: 401,
      message: 'Unauthorized',
    });
    expect((await call()).status).toBe(401);
    expect(mocks.rpc).not.toHaveBeenCalled();
  });

  it('rejects a malformed id before querying', async () => {
    const response = await call('not-a-uuid');
    expect(response.status).toBe(400);
    expect(mocks.ownedFlow).not.toHaveBeenCalled();
    expect(mocks.rpc).not.toHaveBeenCalled();
  });

  it('answers 404 for a flow the caller cannot see (another account) and never calls the RPC', async () => {
    mocks.ownedFlow.mockResolvedValue({ data: null, error: null });
    const response = await call();
    expect(response.status).toBe(404);
    expect(mocks.rpc).not.toHaveBeenCalled();
  });

  it('fails closed (503) when the ownership lookup itself fails', async () => {
    mocks.ownedFlow.mockResolvedValue({ data: null, error: { code: 'XX000' } });
    const response = await call();
    expect(response.status).toBe(503);
    expect(mocks.rpc).not.toHaveBeenCalled();
  });

  it('derives account and user from the session, never from the request, and returns the draft copy', async () => {
    const response = await call();
    expect(response.status).toBe(201);
    expect(mocks.rpc).toHaveBeenCalledTimes(1);
    expect(mocks.rpc).toHaveBeenCalledWith('duplicate_flow_atomic', {
      p_account_id: 'account-1',
      p_user_id: 'user-1',
      p_flow_id: FLOW,
    });
    const json = await response.json();
    expect(json.flow).toMatchObject({
      id: COPY,
      status: 'draft',
      name: 'Copia de A',
    });
    // the copy is re-read scoped to the caller's account
    expect(mocks.adminEqs).toContainEqual(['account_id', 'account-1']);
  });

  it('the route itself never writes: the single RPC (one transaction) is the only mutation', async () => {
    await call();
    expect(mocks.writes).not.toHaveBeenCalled();
    expect(mocks.rpc).toHaveBeenCalledTimes(1);
  });

  it('maps a not-found raised by the RPC (deleted meanwhile / wrong account) to 404', async () => {
    mocks.rpc.mockResolvedValue({
      data: null,
      error: { code: 'P0002', message: 'flow not found' },
    });
    expect((await call()).status).toBe(404);
  });

  it('reports a failed duplication as 500 without echoing database text', async () => {
    mocks.rpc.mockResolvedValue({
      data: null,
      error: { code: '23505', message: 'secret constraint name' },
    });
    const response = await call();
    expect(response.status).toBe(500);
    expect(JSON.stringify(await response.json())).not.toContain(
      'secret constraint name'
    );
  });
});
