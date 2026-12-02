import { ConditionalCheckFailedException, DynamoDBClient } from '@aws-sdk/client-dynamodb';
import { DynamoDBDocumentClient, GetCommand, PutCommand } from '@aws-sdk/lib-dynamodb';

/**
 * Stores one item per idempotency key:
 *   pk            "IDEMPOTENCY#<key>"
 *   requestHash   sha256 of the normalised request body
 *   statusCode    HTTP status of the first answer
 *   response      the first answer's body (the payment)
 *
 * The first writer wins through a conditional put (attribute_not_exists),
 * so two concurrent requests with the same key can never create two payments.
 */
export class DynamoPaymentsRepository {
  constructor({ tableName, region, endpoint, client }) {
    this.tableName = tableName;
    const base = client ?? new DynamoDBClient({ region, endpoint });
    this.doc = DynamoDBDocumentClient.from(base, {
      marshallOptions: { removeUndefinedValues: true },
    });
  }

  async createIfAbsent(item) {
    try {
      await this.doc.send(
        new PutCommand({
          TableName: this.tableName,
          Item: item,
          ConditionExpression: 'attribute_not_exists(pk)',
        }),
      );
      return { created: true, item };
    } catch (err) {
      if (err instanceof ConditionalCheckFailedException || err?.name === 'ConditionalCheckFailedException') {
        const existing = await this.get(item.pk);
        if (!existing) {
          // Should be impossible: the condition failed because the item exists.
          throw new Error('Idempotency record vanished after conditional check failure', { cause: err });
        }
        return { created: false, item: existing };
      }
      throw err;
    }
  }

  async get(pk) {
    const out = await this.doc.send(
      new GetCommand({ TableName: this.tableName, Key: { pk }, ConsistentRead: true }),
    );
    return out.Item;
  }
}

/** In-memory implementation with the same contract, used by unit tests. */
export class InMemoryPaymentsRepository {
  constructor() {
    this.items = new Map();
  }

  async createIfAbsent(item) {
    const existing = this.items.get(item.pk);
    if (existing) return { created: false, item: structuredClone(existing) };
    this.items.set(item.pk, structuredClone(item));
    return { created: true, item };
  }

  async get(pk) {
    const item = this.items.get(pk);
    return item ? structuredClone(item) : undefined;
  }
}
