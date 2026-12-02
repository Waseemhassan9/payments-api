// Configuration is read once at start-up. Missing required values crash the
// process immediately, so a broken deploy fails its health check and the ECS
// circuit breaker rolls it back instead of serving errors.

const REQUIRED = ['PAYMENTS_TABLE', 'API_KEY'];

export function loadConfig(env = process.env) {
  const missing = REQUIRED.filter((name) => !env[name]);
  if (missing.length > 0) {
    throw new Error(`Missing required environment variables: ${missing.join(', ')}`);
  }

  return {
    port: Number(env.PORT ?? 8080),
    host: env.HOST ?? '0.0.0.0',
    tableName: env.PAYMENTS_TABLE,
    // API_KEY comes from AWS Secrets Manager; ECS injects it as an env var
    // when the task starts (task definition "secrets" block).
    apiKey: env.API_KEY,
    region: env.AWS_REGION ?? 'us-east-1',
    // Only set locally / in CI to point at DynamoDB Local or LocalStack.
    dynamoEndpoint: env.DYNAMODB_ENDPOINT || undefined,
    logLevel: env.LOG_LEVEL ?? 'info',
    version: env.APP_VERSION ?? 'dev',
  };
}
