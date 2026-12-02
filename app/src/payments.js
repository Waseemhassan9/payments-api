import { createHash, randomUUID } from 'node:crypto';

export class IdempotencyConflictError extends Error {
  constructor() {
    super('Idempotency-Key was already used with a different request body');
    this.name = 'IdempotencyConflictError';
  }
}

// Every ISO 4217 code the runtime knows about (Node ships full ICU).
const SUPPORTED_CURRENCIES = new Set(Intl.supportedValuesOf('currency'));

export function isSupportedCurrency(code) {
  return SUPPORTED_CURRENCIES.has(code);
}

/** Hash of the normalised request, so "same body" does not depend on JSON key order or whitespace. */
export function hashRequest({ amountMinor, currency }) {
  return createHash('sha256').update(`${amountMinor}|${currency}`).digest('hex');
}

// DynamoDB does not keep the order of map attributes, so the first answer is
// stored as the exact JSON text that was sent. A replay returns that text
// parsed again, which keeps the same fields in the same order, byte for byte.
function decodeStoredResponse(stored) {
  if (typeof stored === 'string') return JSON.parse(stored);
  // Records written before responses were stored as text: rebuild the canonical field order.
  const { id, amountMinor, currency, status, createdAt } = stored;
  return { id, amountMinor, currency, status, createdAt };
}

export class PaymentService {
  constructor({ repository, clock = () => new Date(), idGenerator = randomUUID }) {
    this.repository = repository;
    this.clock = clock;
    this.idGenerator = idGenerator;
  }

  /**
   * Creates a payment, or returns the first answer if this idempotency key was seen before.
   * @returns {{ statusCode: number, body: object, replayed: boolean }}
   */
  async create({ idempotencyKey, amountMinor, currency }) {
    const requestHash = hashRequest({ amountMinor, currency });
    const now = this.clock().toISOString();

    const payment = {
      id: `pay_${this.idGenerator()}`,
      amountMinor,
      currency,
      status: 'created',
      createdAt: now,
    };

    const result = await this.repository.createIfAbsent({
      pk: `IDEMPOTENCY#${idempotencyKey}`,
      idempotencyKey,
      requestHash,
      statusCode: 201,
      response: JSON.stringify(payment),
      createdAt: now,
    });

    if (result.created) {
      return { statusCode: 201, body: payment, replayed: false };
    }

    if (result.item.requestHash !== requestHash) {
      throw new IdempotencyConflictError();
    }

    return { statusCode: result.item.statusCode, body: decodeStoredResponse(result.item.response), replayed: true };
  }
}
