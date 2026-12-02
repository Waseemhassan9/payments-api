import { createHash, randomUUID, timingSafeEqual } from 'node:crypto';
import Fastify from 'fastify';
import { IdempotencyConflictError, isSupportedCurrency } from './payments.js';

const paymentBodySchema = {
  type: 'object',
  additionalProperties: false,
  required: ['amountMinor', 'currency'],
  properties: {
    // Whole minor units only (cents, fils, paisa...). No floats, no strings.
    amountMinor: { type: 'integer', minimum: 1, maximum: Number.MAX_SAFE_INTEGER },
    currency: { type: 'string', pattern: '^[A-Z]{3}$' },
  },
};

const paymentHeadersSchema = {
  type: 'object',
  required: ['idempotency-key'],
  properties: {
    'idempotency-key': {
      type: 'string',
      minLength: 1,
      maxLength: 255,
      pattern: '^[A-Za-z0-9_.:-]+$',
    },
  },
};

function sha256(value) {
  return createHash('sha256').update(value).digest();
}

export function buildApp({ apiKey, paymentService, logger = false, version = 'dev' }) {
  if (!apiKey) throw new Error('apiKey is required');
  const expectedKeyHash = sha256(apiKey);

  const app = Fastify({
    logger,
    bodyLimit: 16 * 1024,
    genReqId: () => randomUUID(),
    ajv: {
      customOptions: {
        // Fastify coerces types by default ("100" -> 100). For money we want
        // the client to send exactly what it means, so coercion is off.
        coerceTypes: false,
        removeAdditional: false,
        allErrors: false,
      },
    },
  });

  app.setErrorHandler((err, request, reply) => {
    if (err.validation) {
      return reply.code(400).send({ error: 'validation_error', message: err.message });
    }
    if (err.statusCode && err.statusCode >= 400 && err.statusCode < 500) {
      return reply.code(err.statusCode).send({ error: err.code ?? 'bad_request', message: err.message });
    }
    request.log.error({ err }, 'unhandled error');
    return reply.code(500).send({ error: 'internal_error', requestId: request.id });
  });

  // Shallow health check: proves the process is up and serving. It does not
  // call DynamoDB, so a short DynamoDB blip does not make the ALB pull every
  // task out of service at once (DynamoDB has its own alarm).
  app.get('/health', async () => ({ status: 'ok', version }));

  app.post(
    '/payments',
    {
      schema: { body: paymentBodySchema, headers: paymentHeadersSchema },
      onRequest: async (request, reply) => {
        const provided = request.headers['x-api-key'];
        if (typeof provided !== 'string' || !timingSafeEqual(sha256(provided), expectedKeyHash)) {
          return reply.code(401).send({ error: 'unauthorized', message: 'Missing or invalid x-api-key' });
        }
      },
    },
    async (request, reply) => {
      const { amountMinor, currency } = request.body;
      if (!isSupportedCurrency(currency)) {
        return reply.code(400).send({ error: 'validation_error', message: `Unsupported currency ${currency}` });
      }

      try {
        const result = await paymentService.create({
          idempotencyKey: request.headers['idempotency-key'],
          amountMinor,
          currency,
        });
        if (result.replayed) reply.header('idempotent-replayed', 'true');
        return reply.code(result.statusCode).send(result.body);
      } catch (err) {
        if (err instanceof IdempotencyConflictError) {
          return reply.code(422).send({ error: 'idempotency_key_reused', message: err.message });
        }
        throw err;
      }
    },
  );

  return app;
}
