'use strict';

const assert = require('node:assert/strict');
const sdk = require('@metask-labs/agentcore');

assert.equal(typeof sdk.Runtime, 'function');
assert.equal(typeof sdk.Session, 'function');
assert.equal(typeof sdk.resolve, 'function');

try {
  const bundle = sdk.resolve(JSON.parse(process.argv[2] || '{}'));
  console.log(JSON.stringify(bundle));
} catch (error) {
  console.log(JSON.stringify({ error: error.message }));
}
