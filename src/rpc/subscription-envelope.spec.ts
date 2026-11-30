import { subscriptionEnvelope } from './rpc.service';

describe('subscriptionEnvelope (0012 trigger kodları)', () => {
  it('MS402 / MS403 zarfa çevrilir, diğerleri dokunulmaz', () => {
    expect(subscriptionEnvelope('MS402', 'm')).toEqual({
      success: false,
      code: 'subscription_required',
      message: 'm',
      data: null,
      error: 'm',
    });
    expect(subscriptionEnvelope('MS403', 'm')?.code).toBe('plan_limit');
    expect(subscriptionEnvelope('23505', 'm')).toBeNull();
  });
});
