import assert from 'node:assert/strict';
import { it } from 'node:test';
import { loadConfig } from '../src/config.js';

it('fails fast when the secret was not injected', () => {
  assert.throws(() => loadConfig({ PAYMENTS_TABLE: 't' }), /API_KEY/);
});

it('fails fast when the table name is missing', () => {
  assert.throws(() => loadConfig({ API_KEY: 'k' }), /PAYMENTS_TABLE/);
});

it('reads config with defaults', () => {
  const config = loadConfig({ PAYMENTS_TABLE: 'payments-staging', API_KEY: 'k' });
  assert.equal(config.port, 8080);
  assert.equal(config.tableName, 'payments-staging');
  assert.equal(config.dynamoEndpoint, undefined);
});
