import assert from 'node:assert/strict';
import test from 'node:test';
import { createAuthHandler, hashPassword } from './auth-worker.js';

function makeKV() {
  const map = new Map();
  return {
    async get(k) { return map.has(k) ? map.get(k) : null; },
    async put(k, v) { map.set(k, String(v)); },
    async delete(k) { map.delete(k); }
  };
}

async function generateP256Device() {
  const pair = await crypto.subtle.generateKey(
    { name: 'ECDSA', namedCurve: 'P-256' },
    true,
    ['sign', 'verify']
  );
  const rawPub = new Uint8Array(await crypto.subtle.exportKey('raw', pair.publicKey));
  return {
    privateKey: pair.privateKey,
    publicKeyB64: Buffer.from(rawPub).toString('base64'),
    async sign(message) {
      const sig = new Uint8Array(
        await crypto.subtle.sign(
          { name: 'ECDSA', hash: 'SHA-256' },
          pair.privateKey,
          new TextEncoder().encode(message)
        )
      );
      return Buffer.from(sig).toString('base64');
    }
  };
}

function makeEnv(kv) {
  return {
    AUTH_KV: kv,
    JWT_SECRET: 'test-jwt-secret-0123456789abcdef',
    ADMIN_SECRET: 'test-admin-secret-0123456789abcdef'
  };
}

async function call(handler, env, method, path, body = null, bearer = '') {
  const headers = {};
  if (body !== null) headers['content-type'] = 'application/json';
  if (bearer) headers['authorization'] = `Bearer ${bearer}`;
  const req = new Request(`https://auth.looooown.cc.cd${path}`, {
    method,
    headers,
    body: body !== null ? JSON.stringify(body) : undefined
  });
  const res = await handler(req, env);
  return { status: res.status, json: await res.json() };
}

test('full auth flow: login, verify, device-signed refresh rotation, logout', async () => {
  let now = 1_760_000_000;
  const kv = makeKV();
  const env = makeEnv(kv);
  const handler = createAuthHandler({ nowSec: () => now });
  const device = await generateP256Device();

  // Admin creates user
  const u = await call(handler, env, 'POST', '/admin/users', {
    username: 'owner',
    password: 'StrongPassword!2026',
    allowedApps: ['shuttle-seat-ios', 'plozz'],
    maxDevices: 2
  }, env.ADMIN_SECRET);
  assert.equal(u.status, 200);
  assert.equal(u.json.ok, true);

  // Wrong password rejected
  const bad = await call(handler, env, 'POST', '/auth/login', {
    username: 'owner',
    password: 'wrong',
    deviceId: 'iphone-dev-001',
    devicePublicKeyB64: device.publicKeyB64,
    appId: 'shuttle-seat-ios'
  });
  assert.equal(bad.status, 401);

  // Valid login
  const login = await call(handler, env, 'POST', '/auth/login', {
    username: 'owner',
    password: 'StrongPassword!2026',
    deviceId: 'iphone-dev-001',
    devicePublicKeyB64: device.publicKeyB64,
    deviceName: 'iPhone 16',
    appId: 'shuttle-seat-ios'
  });
  assert.equal(login.status, 200);
  assert.ok(login.json.accessToken);
  assert.ok(login.json.refreshToken);

  // Verify works
  const verify = await call(handler, env, 'GET', '/auth/verify', null, login.json.accessToken);
  assert.equal(verify.status, 200);
  assert.equal(verify.json.username, 'owner');

  // Refresh with wrong device key fails
  const attacker = await generateP256Device();
  const ts = now + 10;
  const nonce = 'nonce-abcdef123456';
  const badSig = await attacker.sign(`refresh\nowner\niphone-dev-001\n${ts}\n${nonce}\nplozz`);
  const badRef = await call(handler, env, 'POST', '/auth/refresh', {
    username: 'owner',
    deviceId: 'iphone-dev-001',
    refreshToken: login.json.refreshToken,
    timestamp: ts,
    nonce,
    signatureB64: badSig,
    appId: 'plozz'
  });
  assert.equal(badRef.status, 401);
  assert.equal(badRef.json.error, 'invalid_device_signature');

  // Refresh with valid device key succeeds and rotates token
  const nonce2 = 'nonce-zyxwvu654321';
  const goodSig = await device.sign(`refresh\nowner\niphone-dev-001\n${ts}\n${nonce2}\nplozz`);
  const okRef = await call(handler, env, 'POST', '/auth/refresh', {
    username: 'owner',
    deviceId: 'iphone-dev-001',
    refreshToken: login.json.refreshToken,
    timestamp: ts,
    nonce: nonce2,
    signatureB64: goodSig,
    appId: 'plozz'
  });
  assert.equal(okRef.status, 200);
  assert.notEqual(okRef.json.refreshToken, login.json.refreshToken);

  // Replaying same nonce rejected
  const replay = await call(handler, env, 'POST', '/auth/refresh', {
    username: 'owner',
    deviceId: 'iphone-dev-001',
    refreshToken: okRef.json.refreshToken,
    timestamp: ts,
    nonce: nonce2,
    signatureB64: goodSig,
    appId: 'plozz'
  });
  assert.equal(replay.status, 401);
  assert.equal(replay.json.error, 'replayed_nonce');

  // Old refresh token rejected
  const nonce3 = 'nonce-fresh1234567';
  const sig3 = await device.sign(`refresh\nowner\niphone-dev-001\n${ts}\n${nonce3}\nplozz`);
  const oldRt = await call(handler, env, 'POST', '/auth/refresh', {
    username: 'owner',
    deviceId: 'iphone-dev-001',
    refreshToken: login.json.refreshToken,
    timestamp: ts,
    nonce: nonce3,
    signatureB64: sig3,
    appId: 'plozz'
  });
  assert.equal(oldRt.status, 401);

  // Logout revokes access
  const out = await call(handler, env, 'POST', '/auth/logout', {}, okRef.json.accessToken);
  assert.equal(out.status, 200);
  const verifyAfter = await call(handler, env, 'GET', '/auth/verify', null, okRef.json.accessToken);
  assert.equal(verifyAfter.status, 401);
});

test('device limit, rate limit, app allowlist, and global revoke', async () => {
  const now = 1_760_000_000;
  const kv = makeKV();
  const env = makeEnv(kv);
  const handler = createAuthHandler({ nowSec: () => now });
  const hash = await hashPassword('Passw0rd!999');
  await call(handler, env, 'POST', '/admin/users', {
    username: 'alice',
    passwordHash: hash,
    allowedApps: ['shuttle-seat-ios'],
    maxDevices: 1
  }, env.ADMIN_SECRET);

  const d1 = await generateP256Device();
  const d2 = await generateP256Device();

  // Disallowed app blocked
  const disallowed = await call(handler, env, 'POST', '/auth/login', {
    username: 'alice',
    password: 'Passw0rd!999',
    deviceId: 'alice-dev-001',
    devicePublicKeyB64: d1.publicKeyB64,
    appId: 'plozz'
  });
  assert.equal(disallowed.status, 403);

  // Device 1 logs in
  const l1 = await call(handler, env, 'POST', '/auth/login', {
    username: 'alice',
    password: 'Passw0rd!999',
    deviceId: 'alice-dev-001',
    devicePublicKeyB64: d1.publicKeyB64,
    appId: 'shuttle-seat-ios'
  });
  assert.equal(l1.status, 200);

  // Device 2 blocked by maxDevices=1
  const l2 = await call(handler, env, 'POST', '/auth/login', {
    username: 'alice',
    password: 'Passw0rd!999',
    deviceId: 'alice-dev-002',
    devicePublicKeyB64: d2.publicKeyB64,
    appId: 'shuttle-seat-ios'
  });
  assert.equal(l2.status, 403);
  assert.equal(l2.json.error, 'device_limit_reached');

  // Global revoke invalidates active JWT
  const rev = await call(handler, env, 'POST', '/admin/revoke', { global: true }, env.ADMIN_SECRET);
  assert.equal(rev.status, 200);
  const v = await call(handler, env, 'GET', '/auth/verify', null, l1.json.accessToken);
  assert.equal(v.status, 401);
  assert.equal(v.json.error, 'session_invalidated');

  // Brute force lockout after 5 failures
  for (let i = 0; i < 5; i++) {
    const f = await call(handler, env, 'POST', '/auth/login', {
      username: 'alice',
      password: 'bad-password',
      deviceId: 'alice-dev-001',
      devicePublicKeyB64: d1.publicKeyB64,
      appId: 'shuttle-seat-ios'
    });
    assert.equal(f.status, 401);
  }
  const locked = await call(handler, env, 'POST', '/auth/login', {
    username: 'alice',
    password: 'Passw0rd!999',
    deviceId: 'alice-dev-001',
    devicePublicKeyB64: d1.publicKeyB64,
    appId: 'shuttle-seat-ios'
  });
  assert.equal(locked.status, 429);
});
