import { buildApp } from './app.js';
import { loadConfig } from './config.js';
import { PaymentService } from './payments.js';
import { DynamoPaymentsRepository } from './repository.js';

const config = loadConfig();

const repository = new DynamoPaymentsRepository({
  tableName: config.tableName,
  region: config.region,
  endpoint: config.dynamoEndpoint,
});

const app = buildApp({
  apiKey: config.apiKey,
  paymentService: new PaymentService({ repository }),
  version: config.version,
  logger: {
    level: config.logLevel,
    redact: ['req.headers["x-api-key"]', 'req.headers.authorization'],
  },
});

// ECS sends SIGTERM and waits (stopTimeout) before SIGKILL. Stop accepting new
// connections and let in-flight payments finish. The ALB has already
// deregistered the target by the time this matters.
for (const signal of ['SIGTERM', 'SIGINT']) {
  process.once(signal, async () => {
    app.log.info({ signal }, 'shutting down');
    try {
      await app.close();
      process.exit(0);
    } catch (err) {
      app.log.error({ err }, 'error during shutdown');
      process.exit(1);
    }
  });
}

try {
  await app.listen({ port: config.port, host: config.host });
} catch (err) {
  app.log.error({ err }, 'failed to start');
  process.exit(1);
}
