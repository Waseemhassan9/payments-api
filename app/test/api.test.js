import assert from 'node:assert/strict';
import { describe, it, beforeEach, afterEach } from 'node:test';
import { buildApp } from '../src/app.js';
import { PaymentService } from '../src/payments.js';
import { InMemoryPaymentsRepository } from '../src/repository.js';

const API_KEY = 'test-api-key';

function post(app, { key = 'key-1', body = { amountMinor: 1050, currency: 'USD' }, apiKey = API_KEY, rawBody } = {}) {
  // Pass null to omit a header (undefined would pick up the default value).
  const headers = { 'content-type': 'application/json' };
  if (key !== null) headers['idempotency-key'] = key;
  if (apiKey !== null) headers['x-api-key'] = apiKey;
  return app.inject({ method: 'POST', url: '/payments', headers, payload: rawBody ?? JSON.stringify(body) });
}

describe('payments API', () => {
  let app;
  let repository;

  beforeEach(async () => {
    repository = new InMemoryPaymentsRepository();
    let n = 0;
    const paymentService = new PaymentService({
      repository,
      clock: () => new Date('2026-12-01T12:00:00.000Z'),
      idGenerator: () => `id-${++n}`,
    });
    app = buildApp({ apiKey: API_KEY, paymentService, version: 'abc123' });
    await app.ready();
  });

  afterEach(() => app.close());

  it('GET /health returns ok and the version', async () => {
    const res = await app.inject({ method: 'GET', url: '/health' });
    assert.equal(res.statusCode, 200);
    assert.deepEqual(res.json(), { status: 'ok', version: 'abc123' });
  });

  it('creates a payment', async () => {
    const res = await post(app);
    assert.equal(res.statusCode, 201);
    assert.deepEqual(res.json(), {
      id: 'pay_id-1',
      amountMinor: 1050,
      currency: 'USD',
      status: 'created',
      createdAt: '2026-12-01T12:00:00.000Z',
    });
    assert.equal(res.headers['idempotent-replayed'], undefined);
  });

  it('same key + same body returns the first answer and stores one payment', async () => {
    const first = await post(app);
    const second = await post(app);
    assert.equal(second.statusCode, 201);
    assert.deepEqual(second.json(), first.json());
    assert.equal(second.headers['idempotent-replayed'], 'true');
    assert.equal(repository.items.size, 1);
  });

  it('replay is byte-identical even if storage returns fields in another order', async () => {
    // DynamoDB returns map attributes in arbitrary order; simulate that.
    const realGet = repository.createIfAbsent.bind(repository);
    const first = await post(app, { key: 'order' });
    repository.createIfAbsent = async (item) => {
      const result = await realGet(item);
      if (!result.created) {
        const reorder = (o) => Object.fromEntries(Object.entries(o).reverse());
        result.item = reorder(result.item);
        if (typeof result.item.response === 'object') result.item.response = reorder(result.item.response);
      }
      return result;
    };
    const second = await post(app, { key: 'order' });
    assert.equal(second.body, first.body);
  });

  it('replays records stored before responses were kept as text', async () => {
    repository.items.set('IDEMPOTENCY#legacy', {
      pk: 'IDEMPOTENCY#legacy',
      requestHash: (await import('../src/payments.js')).hashRequest({ amountMinor: 1050, currency: 'USD' }),
      statusCode: 201,
      response: { createdAt: 't', status: 'created', currency: 'USD', amountMinor: 1050, id: 'pay_old' },
    });
    const res = await post(app, { key: 'legacy' });
    assert.equal(res.body, '{"id":"pay_old","amountMinor":1050,"currency":"USD","status":"created","createdAt":"t"}');
  });

  it('same body with different JSON key order counts as the same request', async () => {
    const first = await post(app, { rawBody: '{"amountMinor":500,"currency":"EUR"}' });
    const second = await post(app, { rawBody: '{ "currency": "EUR", "amountMinor": 500 }' });
    assert.equal(second.statusCode, 201);
    assert.deepEqual(second.json(), first.json());
  });

  it('same key + different body is rejected with 422', async () => {
    await post(app);
    const res = await post(app, { body: { amountMinor: 9999, currency: 'USD' } });
    assert.equal(res.statusCode, 422);
    assert.equal(res.json().error, 'idempotency_key_reused');
    assert.equal(repository.items.size, 1);
  });

  it('different keys create different payments', async () => {
    const a = await post(app, { key: 'a' });
    const b = await post(app, { key: 'b' });
    assert.notEqual(a.json().id, b.json().id);
    assert.equal(repository.items.size, 2);
  });

  it('concurrent requests with the same key create exactly one payment', async () => {
    const results = await Promise.all(Array.from({ length: 20 }, () => post(app, { key: 'race' })));
    const ids = new Set(results.map((r) => r.json().id));
    assert.equal(ids.size, 1);
    assert.ok(results.every((r) => r.statusCode === 201));
    assert.equal(repository.items.size, 1);
  });

  describe('validation', () => {
    const cases = [
      ['float amount', { amountMinor: 10.5, currency: 'USD' }],
      ['string amount (no type coercion)', { amountMinor: '1050', currency: 'USD' }],
      ['zero amount', { amountMinor: 0, currency: 'USD' }],
      ['negative amount', { amountMinor: -1, currency: 'USD' }],
      ['amount above safe integer range', { amountMinor: 2 ** 53, currency: 'USD' }],
      ['missing amount', { currency: 'USD' }],
      ['missing currency', { amountMinor: 100 }],
      ['lowercase currency', { amountMinor: 100, currency: 'usd' }],
      ['unknown currency', { amountMinor: 100, currency: 'ZZZ' }],
      ['extra field', { amountMinor: 100, currency: 'USD', amount: 1 }],
    ];

    for (const [name, body] of cases) {
      it(`rejects ${name} with 400`, async () => {
        const res = await post(app, { body });
        assert.equal(res.statusCode, 400, res.body);
        assert.equal(repository.items.size, 0);
      });
    }

    it('rejects a missing Idempotency-Key with 400', async () => {
      const res = await post(app, { key: null });
      assert.equal(res.statusCode, 400);
    });

    it('rejects an Idempotency-Key with unsafe characters', async () => {
      const res = await post(app, { key: 'bad key/../' });
      assert.equal(res.statusCode, 400);
    });

    it('rejects malformed JSON with 400', async () => {
      const res = await post(app, { rawBody: '{"amountMinor":' });
      assert.equal(res.statusCode, 400);
    });

    it('rejects a non-JSON content type with 415', async () => {
      const res = await app.inject({
        method: 'POST',
        url: '/payments',
        headers: { 'content-type': 'application/xml', 'idempotency-key': 'k', 'x-api-key': API_KEY },
        payload: '<amount>1</amount>',
      });
      assert.equal(res.statusCode, 415);
    });
  });

  describe('authentication', () => {
    it('rejects a missing API key with 401', async () => {
      const res = await post(app, { apiKey: null });
      assert.equal(res.statusCode, 401);
      assert.equal(repository.items.size, 0);
    });

    it('rejects a wrong API key with 401', async () => {
      const res = await post(app, { apiKey: 'nope' });
      assert.equal(res.statusCode, 401);
    });
  });

  it('returns 500 without leaking internals when storage fails', async () => {
    repository.createIfAbsent = async () => {
      throw new Error('dynamodb exploded: arn:aws:dynamodb:secret-detail');
    };
    const res = await post(app);
    assert.equal(res.statusCode, 500);
    assert.equal(res.json().error, 'internal_error');
    assert.ok(!res.body.includes('arn:aws'));
  });
});
