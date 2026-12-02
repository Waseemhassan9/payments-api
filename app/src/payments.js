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
      response: payment,
      createdAt: now,
    });

    if (result.created) {
      return { statusCode: 201, body: payment, replayed: false };
    }

    if (result.item.requestHash !== requestHash) {
      throw new IdempotencyConflictError();
    }

    return { statusCode: result.item.statusCode, body: result.item.response, replayed: true };
  }
}
