// Runs against a real DynamoDB API (DynamoDB Local in CI, or LocalStack).
// Skipped unless DYNAMODB_ENDPOINT is set, so `npm test` works offline.
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { after, before, describe, it } from 'node:test';
import { CreateTableCommand, DeleteTableCommand, DynamoDBClient, waitUntilTableExists } from '@aws-sdk/client-dynamodb';
import { PaymentService } from '../src/payments.js';
import { DynamoPaymentsRepository } from '../src/repository.js';

const endpoint = process.env.DYNAMODB_ENDPOINT;

describe('DynamoPaymentsRepository (integration)', { skip: !endpoint && 'DYNAMODB_ENDPOINT not set' }, () => {
  const tableName = `payments-it-${randomUUID()}`;
  const client = new DynamoDBClient({
    endpoint,
    region: 'us-east-1',
    credentials: { accessKeyId: 'local', secretAccessKey: 'local' },
  });
  const repository = new DynamoPaymentsRepository({ tableName, client });
  const service = new PaymentService({ repository });

  before(async () => {
    await client.send(
      new CreateTableCommand({
        TableName: tableName,
        BillingMode: 'PAY_PER_REQUEST',
        AttributeDefinitions: [{ AttributeName: 'pk', AttributeType: 'S' }],
        KeySchema: [{ AttributeName: 'pk', KeyType: 'HASH' }],
      }),
    );
    await waitUntilTableExists({ client, maxWaitTime: 30 }, { TableName: tableName });
  });

  after(async () => {
    await client.send(new DeleteTableCommand({ TableName: tableName }));
  });

  it('replays the first answer for the same key and body', async () => {
    const first = await service.create({ idempotencyKey: 'it-1', amountMinor: 100, currency: 'PKR' });
    const second = await service.create({ idempotencyKey: 'it-1', amountMinor: 100, currency: 'PKR' });
    assert.equal(first.replayed, false);
    assert.equal(second.replayed, true);
    assert.deepEqual(second.body, first.body);
  });

  it('only one of many concurrent writers wins', async () => {
    const results = await Promise.all(
      Array.from({ length: 15 }, () => service.create({ idempotencyKey: 'it-race', amountMinor: 7, currency: 'USD' })),
    );
    assert.equal(new Set(results.map((r) => r.body.id)).size, 1);
    assert.equal(results.filter((r) => !r.replayed).length, 1);
  });

  it('rejects a reused key with a different body', async () => {
    await service.create({ idempotencyKey: 'it-2', amountMinor: 100, currency: 'USD' });
    await assert.rejects(
      service.create({ idempotencyKey: 'it-2', amountMinor: 101, currency: 'USD' }),
      { name: 'IdempotencyConflictError' },
    );
  });
});
