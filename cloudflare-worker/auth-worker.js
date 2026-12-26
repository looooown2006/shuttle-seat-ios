/**
 * Shared Auth Gate Worker for shuttle-seat-ios & Plozz (auth.looooown.cc.cd).
 * Zero dependencies; pure Web Crypto API (PBKDF2-SHA256 + HS256 JWT + P-256 ECDSA device binding).
 *
 * Bindings:
 *   - KV namespace: AUTH_KV
 * Secrets:
 *   - JWT_SECRET    (>= 32 random chars)
 *   - ADMIN_SECRET  (>= 32 random chars)
 */

const ACCESS_TTL_SECONDS = 24 * 60 * 60;
const REFRESH_TTL_SECONDS = 30 * 24 * 60 * 60;
const REPLAY_WINDOW_SECONDS = 300;
const NONCE_TTL_SECONDS = 600;
const MAX_BODY_BYTES = 16384;
const PBKDF2_ITERATIONS = 100000;
const RATE_LIMIT_MAX_FAILS = 5;
const RATE_LIMIT_WINDOW_SECONDS = 15 * 60;
const DEFAULT_MAX_DEVICES = 2;

const USERNAME_RE = /^[a-zA-Z0-9._-]{2,64}$/;
const DEVICE_ID_RE = /^[a-zA-Z0-9._:-]{8,128}$/;
const APP_ID_RE = /^[a-zA-Z0-9._-]{2,64}$/;
const NONCE_RE = /^[a-zA-Z0-9_-]{12,128}$/;

const textEncoder = new TextEncoder();
const textDecoder = new TextDecoder();

function bytesToBase64Url(bytes) {
  let bin = '';
  for (let i = 0; i < bytes.length; i++) {
    bin += String.fromCharCode(bytes[i]);
  }
  return btoa(bin).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
}

function base64UrlToBytes(input) {
  if (typeof input !== 'string' || !input) throw new Error('invalid base64url');
  const norm = input.replace(/-/g, '+').replace(/_/g, '/');
  const padLen = (4 - (norm.length % 4)) % 4;
  const bin = atob(norm + '='.repeat(padLen));
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) {
    out[i] = bin.charCodeAt(i);
  }
  return out;
}

function bytesToBase64(bytes) {
  let bin = '';
  for (let i = 0; i < bytes.length; i++) {
    bin += String.fromCharCode(bytes[i]);
  }
  return btoa(bin);
}

function base64ToBytes(input) {
  if (typeof input !== 'string' || !input) throw new Error('invalid base64');
  const clean = input.replace(/\s+/g, '');
  const bin = atob(clean);
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) {
    out[i] = bin.charCodeAt(i);
  }
  return out;
}

async function sha256Bytes(data) {
  const buf = typeof data === 'string' ? textEncoder.encode(data) : data;
  return new Uint8Array(await crypto.subtle.digest('SHA-256', buf));
}

async function sha256Hex(data) {
  const bytes = await sha256Bytes(data);
  let out = '';
  for (let i = 0; i < bytes.length; i++) {
    out += bytes[i].toString(16).padStart(2, '0');
  }
  return out;
}

async function constantTimeEqualBytes(a, b) {
  if (a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) {
    diff |= a[i] ^ b[i];
  }
  return diff === 0;
}

async function constantTimeEqualStr(a, b) {
  const [ha, hb] = await Promise.all([sha256Bytes(String(a)), sha256Bytes(String(b))]);
  return constantTimeEqualBytes(ha, hb);
}

function randomBase64Url(numBytes = 32) {
  const bytes = new Uint8Array(numBytes);
  crypto.getRandomValues(bytes);
  return bytesToBase64Url(bytes);
}

export async function hashPassword(password, saltBytes = null, iterations = PBKDF2_ITERATIONS) {
  const salt = saltBytes || crypto.getRandomValues(new Uint8Array(16));
  const keyMaterial = await crypto.subtle.importKey(
    'raw',
    textEncoder.encode(password),
    'PBKDF2',
    false,
    ['deriveBits']
  );
  const bits = await crypto.subtle.deriveBits(
    { name: 'PBKDF2', hash: 'SHA-256', salt, iterations },
    keyMaterial,
    256
  );
  return `pbkdf2$${iterations}$${bytesToBase64Url(salt)}$${bytesToBase64Url(new Uint8Array(bits))}`;
}

export async function verifyPassword(password, storedHash) {
  if (typeof password !== 'string' || typeof storedHash !== 'string') return false;
  const parts = storedHash.split('$');
  if (parts.length !== 4 || parts[0] !== 'pbkdf2') return false;
  const iterations = Number(parts[1]);
  if (!Number.isInteger(iterations) || iterations < 10000 || iterations > 500000) return false;
  let salt, expected;
  try {
    salt = base64UrlToBytes(parts[2]);
    expected = base64UrlToBytes(parts[3]);
  } catch {
    return false;
  }
  const keyMaterial = await crypto.subtle.importKey(
    'raw',
    textEncoder.encode(password),
    'PBKDF2',
    false,
    ['deriveBits']
  );
  const actual = new Uint8Array(
    await crypto.subtle.deriveBits(
      { name: 'PBKDF2', hash: 'SHA-256', salt, iterations },
      keyMaterial,
      expected.length * 8
    )
  );
  return constantTimeEqualBytes(actual, expected);
}

async function signJwt(payload, secret) {
  const headerB64 = bytesToBase64Url(textEncoder.encode(JSON.stringify({ alg: 'HS256', typ: 'JWT' })));
  const payloadB64 = bytesToBase64Url(textEncoder.encode(JSON.stringify(payload)));
  const signingInput = `${headerB64}.${payloadB64}`;
  const key = await crypto.subtle.importKey(
    'raw',
    textEncoder.encode(secret),
    { name: 'HMAC', hash: 'SHA-256' },
    false,
    ['sign']
  );
  const sig = new Uint8Array(await crypto.subtle.sign('HMAC', key, textEncoder.encode(signingInput)));
  return `${signingInput}.${bytesToBase64Url(sig)}`;
}

async function verifyJwt(token, secret, nowSec) {
  if (typeof token !== 'string' || !secret) return null;
  const parts = token.split('.');
  if (parts.length !== 3) return null;
  let header, payload, sigBytes;
  try {
    header = JSON.parse(textDecoder.decode(base64UrlToBytes(parts[0])));
    if (!header || header.alg !== 'HS256') return null;
    payload = JSON.parse(textDecoder.decode(base64UrlToBytes(parts[1])));
    sigBytes = base64UrlToBytes(parts[2]);
  } catch {
    return null;
  }
  const signingInput = `${parts[0]}.${parts[1]}`;
  const key = await crypto.subtle.importKey(
    'raw',
    textEncoder.encode(secret),
    { name: 'HMAC', hash: 'SHA-256' },
    false,
    ['verify']
  );
  const valid = await crypto.subtle.verify('HMAC', key, sigBytes, textEncoder.encode(signingInput));
  if (!valid) return null;
  if (!payload || typeof payload !== 'object') return null;
  if (typeof payload.exp !== 'number' || payload.exp <= nowSec) return null;
  return payload;
}

async function verifyDeviceSignature(publicKeyB64, message, signatureB64) {
  let rawKey, rawSig;
  try {
    rawKey = base64ToBytes(publicKeyB64);
    rawSig = base64ToBytes(signatureB64);
  } catch {
    return false;
  }
  // Apple CryptoKit P256.Signing.PublicKey.x963Representation: 65 bytes (0x04 || X || Y)
  if (rawKey.length !== 65 || rawKey[0] !== 0x04) return false;
  // Apple CryptoKit P256.Signing.ECDSASignature.rawRepresentation: 64 bytes (r || s)
  if (rawSig.length !== 64) return false;
  try {
    const key = await crypto.subtle.importKey(
      'raw',
      rawKey,
      { name: 'ECDSA', namedCurve: 'P-256' },
      false,
      ['verify']
    );
    return await crypto.subtle.verify(
      { name: 'ECDSA', hash: 'SHA-256' },
      key,
      rawSig,
      textEncoder.encode(message)
    );
  } catch {
    return false;
  }
}

function validatePublicKey(publicKeyB64) {
  try {
    const raw = base64ToBytes(publicKeyB64);
    return raw.length === 65 && raw[0] === 0x04;
  } catch {
    return false;
  }
}

function jsonResp(data, status = 200) {
  return new Response(JSON.stringify(data), {
    status,
    headers: {
      'content-type': 'application/json; charset=utf-8',
      'cache-control': 'no-store',
      'x-content-type-options': 'nosniff',
      'x-frame-options': 'DENY'
    }
  });
}

async function readJsonWithLimit(request, maxBytes = MAX_BODY_BYTES) {
  const cl = request.headers.get('content-length');
  if (cl != null && Number.isFinite(Number(cl)) && Number(cl) > maxBytes) {
    return { error: 'payload_too_large', status: 413 };
  }
  const text = await request.text();
  if (textEncoder.encode(text).byteLength > maxBytes) {
    return { error: 'payload_too_large', status: 413 };
  }
  try {
    const data = JSON.parse(text);
    if (!data || typeof data !== 'object' || Array.isArray(data)) {
      return { error: 'invalid_json', status: 400 };
    }
    return { data };
  } catch {
    return { error: 'invalid_json', status: 400 };
  }
}

function extractBearer(request) {
  const auth = (request.headers.get('authorization') || '').trim();
  const m = auth.match(/^Bearer\s+(.+)$/i);
  return m ? m[1].trim() : '';
}

function isAppAllowed(user, appId) {
  const allowed = Array.isArray(user?.allowedApps) ? user.allowedApps : ['*'];
  return allowed.includes('*') || allowed.includes(appId);
}

async function getGlobalVersion(kv) {
  const raw = await kv.get('meta:global_version');
  const n = Number(raw);
  return Number.isInteger(n) && n >= 1 ? n : 1;
}

async function getJson(kv, key) {
  const raw = await kv.get(key);
  if (!raw) return null;
  try {
    return JSON.parse(raw);
  } catch {
    return null;
  }
}

async function isRateLimited(kv, key, nowSec) {
  const rec = await getJson(kv, key);
  if (!rec) return false;
  if (rec.until && rec.until > nowSec) return true;
  return false;
}

async function recordFailure(kv, key, nowSec) {
  const rec = (await getJson(kv, key)) || { count: 0, until: 0 };
  if (rec.until && rec.until <= nowSec) {
    rec.count = 0;
    rec.until = 0;
  }
  rec.count += 1;
  if (rec.count >= RATE_LIMIT_MAX_FAILS) {
    rec.until = nowSec + RATE_LIMIT_WINDOW_SECONDS;
  }
  await kv.put(key, JSON.stringify(rec), { expirationTtl: RATE_LIMIT_WINDOW_SECONDS + 60 });
}

async function clearFailures(kv, key) {
  await kv.delete(key);
}

async function getUserDevicesIndex(kv, username) {
  const list = await getJson(kv, `user_devices:${username}`);
  return Array.isArray(list) ? list : [];
}

export function createAuthHandler(deps = {}) {
  const nowFn = deps.nowSec || (() => Math.floor(Date.now() / 1000));

  return async function handleRequest(request, env) {
    const url = new URL(request.url);
    const method = (request.method || 'GET').toUpperCase();
    const kv = env?.AUTH_KV;
    const jwtSecret = String(env?.JWT_SECRET || '').trim();
    const adminSecret = String(env?.ADMIN_SECRET || '').trim();
    const nowSec = nowFn();

    if (method === 'GET' && url.pathname === '/health') {
      return jsonResp({
        ok: true,
        kv: Boolean(kv),
        authConfigured: jwtSecret.length >= 16,
        adminConfigured: adminSecret.length >= 16
      });
    }

    if (!kv || jwtSecret.length < 16) {
      return jsonResp({ ok: false, error: 'server_not_configured' }, 500);
    }

    // POST /auth/login
    if (method === 'POST' && url.pathname === '/auth/login') {
      const parsed = await readJsonWithLimit(request);
      if (parsed.error) return jsonResp({ ok: false, error: parsed.error }, parsed.status);
      const { username, password, deviceId, devicePublicKeyB64, deviceName, appId } = parsed.data;
      const u = String(username || '').trim().toLowerCase();
      const did = String(deviceId || '').trim();
      const app = String(appId || 'shuttle-seat-ios').trim();
      const pub = String(devicePublicKeyB64 || '').trim();
      const ip = (request.headers.get('cf-connecting-ip') || 'unknown').trim();

      if (!USERNAME_RE.test(u) || typeof password !== 'string' || !password || !DEVICE_ID_RE.test(did) || !APP_ID_RE.test(app) || !validatePublicKey(pub)) {
        return jsonResp({ ok: false, error: 'invalid_request' }, 400);
      }

      const ipKey = `rl:ip:${await sha256Hex(ip)}`;
      const userKey = `rl:user:${u}`;
      if ((await isRateLimited(kv, ipKey, nowSec)) || (await isRateLimited(kv, userKey, nowSec))) {
        return jsonResp({ ok: false, error: 'too_many_attempts' }, 429);
      }

      const user = await getJson(kv, `user:${u}`);
      const okPass = user && !user.disabled ? await verifyPassword(password, user.passwordHash) : false;
      if (!okPass) {
        await Promise.all([recordFailure(kv, ipKey, nowSec), recordFailure(kv, userKey, nowSec)]);
        return jsonResp({ ok: false, error: 'invalid_credentials' }, 401);
      }
      if (!isAppAllowed(user, app)) {
        return jsonResp({ ok: false, error: 'app_not_allowed' }, 403);
      }

      await Promise.all([clearFailures(kv, ipKey), clearFailures(kv, userKey)]);

      const maxDevices = Number.isInteger(user.maxDevices) && user.maxDevices > 0 ? user.maxDevices : DEFAULT_MAX_DEVICES;
      let deviceIds = await getUserDevicesIndex(kv, u);
      const existingDev = await getJson(kv, `device:${u}:${did}`);
      const activeIds = [];
      for (const id of deviceIds) {
        if (id === did) continue;
        const d = await getJson(kv, `device:${u}:${id}`);
        if (d && !d.revoked && d.refreshExpiresAt > nowSec) {
          activeIds.push(id);
        }
      }
      if (!existingDev || existingDev.revoked || existingDev.refreshExpiresAt <= nowSec) {
        if (activeIds.length >= maxDevices) {
          return jsonResp({ ok: false, error: 'device_limit_reached', maxDevices }, 403);
        }
      }

      const refreshToken = randomBase64Url(32);
      const refreshHash = await sha256Hex(refreshToken);
      const devRecord = {
        username: u,
        deviceId: did,
        deviceName: String(deviceName || 'iOS').slice(0, 64),
        publicKeyB64: pub,
        refreshHash,
        refreshExpiresAt: nowSec + REFRESH_TTL_SECONDS,
        revoked: false,
        appId: app,
        createdAt: existingDev?.createdAt || nowSec,
        lastSeenAt: nowSec
      };
      activeIds.push(did);
      await kv.put(`device:${u}:${did}`, JSON.stringify(devRecord), { expirationTtl: REFRESH_TTL_SECONDS + 3600 });
      await kv.put(`user_devices:${u}`, JSON.stringify(activeIds));

      const globalVersion = await getGlobalVersion(kv);
      const userVersion = Number.isInteger(user.version) ? user.version : 1;
      const exp = nowSec + ACCESS_TTL_SECONDS;
      const accessToken = await signJwt(
        { sub: u, did, app, gv: globalVersion, uv: userVersion, iat: nowSec, exp },
        jwtSecret
      );

      return jsonResp({
        ok: true,
        username: u,
        deviceId: did,
        appId: app,
        accessToken,
        refreshToken,
        expiresAt: exp,
        globalVersion,
        userVersion
      });
    }

    // POST /auth/refresh
    if (method === 'POST' && url.pathname === '/auth/refresh') {
      const parsed = await readJsonWithLimit(request);
      if (parsed.error) return jsonResp({ ok: false, error: parsed.error }, parsed.status);
      const { username, deviceId, refreshToken, timestamp, nonce, signatureB64, appId } = parsed.data;
      const u = String(username || '').trim().toLowerCase();
      const did = String(deviceId || '').trim();
      const app = String(appId || 'shuttle-seat-ios').trim();
      const ts = Number(timestamp);
      const n = String(nonce || '').trim();
      const rt = String(refreshToken || '').trim();
      const sig = String(signatureB64 || '').trim();

      if (!USERNAME_RE.test(u) || !DEVICE_ID_RE.test(did) || !APP_ID_RE.test(app) || !Number.isInteger(ts) || !NONCE_RE.test(n) || !rt || !sig) {
        return jsonResp({ ok: false, error: 'invalid_request' }, 400);
      }
      if (Math.abs(nowSec - ts) > REPLAY_WINDOW_SECONDS) {
        return jsonResp({ ok: false, error: 'timestamp_out_of_window' }, 401);
      }

      const nonceKey = `nonce:${await sha256Hex(`${u}:${did}:${n}`)}`;
      if (await kv.get(nonceKey)) {
        return jsonResp({ ok: false, error: 'replayed_nonce' }, 401);
      }

      const [user, dev] = await Promise.all([
        getJson(kv, `user:${u}`),
        getJson(kv, `device:${u}:${did}`)
      ]);
      if (!user || user.disabled || !isAppAllowed(user, app)) {
        return jsonResp({ ok: false, error: 'account_revoked' }, 401);
      }
      if (!dev || dev.revoked || dev.refreshExpiresAt <= nowSec) {
        return jsonResp({ ok: false, error: 'device_revoked' }, 401);
      }
      const rtHash = await sha256Hex(rt);
      if (!(await constantTimeEqualStr(rtHash, dev.refreshHash))) {
        return jsonResp({ ok: false, error: 'invalid_refresh_token' }, 401);
      }

      const canonical = `refresh\n${u}\n${did}\n${ts}\n${n}\n${app}`;
      const sigOk = await verifyDeviceSignature(dev.publicKeyB64, canonical, sig);
      if (!sigOk) {
        return jsonResp({ ok: false, error: 'invalid_device_signature' }, 401);
      }

      await kv.put(nonceKey, '1', { expirationTtl: NONCE_TTL_SECONDS });

      const newRefresh = randomBase64Url(32);
      dev.refreshHash = await sha256Hex(newRefresh);
      dev.refreshExpiresAt = nowSec + REFRESH_TTL_SECONDS;
      dev.lastSeenAt = nowSec;
      dev.appId = app;
      await kv.put(`device:${u}:${did}`, JSON.stringify(dev), { expirationTtl: REFRESH_TTL_SECONDS + 3600 });

      const globalVersion = await getGlobalVersion(kv);
      const userVersion = Number.isInteger(user.version) ? user.version : 1;
      const exp = nowSec + ACCESS_TTL_SECONDS;
      const accessToken = await signJwt(
        { sub: u, did, app, gv: globalVersion, uv: userVersion, iat: nowSec, exp },
        jwtSecret
      );

      return jsonResp({
        ok: true,
        username: u,
        deviceId: did,
        appId: app,
        accessToken,
        refreshToken: newRefresh,
        expiresAt: exp,
        globalVersion,
        userVersion
      });
    }

    // GET /auth/verify
    if (method === 'GET' && url.pathname === '/auth/verify') {
      const token = extractBearer(request);
      const payload = await verifyJwt(token, jwtSecret, nowSec);
      if (!payload) return jsonResp({ ok: false, error: 'invalid_token' }, 401);
      const [globalVersion, user, dev] = await Promise.all([
        getGlobalVersion(kv),
        getJson(kv, `user:${payload.sub}`),
        getJson(kv, `device:${payload.sub}:${payload.did}`)
      ]);
      if (!user || user.disabled || !isAppAllowed(user, payload.app)) {
        return jsonResp({ ok: false, error: 'account_revoked' }, 401);
      }
      if (!dev || dev.revoked) {
        return jsonResp({ ok: false, error: 'device_revoked' }, 401);
      }
      const userVersion = Number.isInteger(user.version) ? user.version : 1;
      if (payload.gv !== globalVersion || payload.uv !== userVersion) {
        return jsonResp({ ok: false, error: 'session_invalidated' }, 401);
      }
      return jsonResp({
        ok: true,
        username: payload.sub,
        deviceId: payload.did,
        appId: payload.app,
        expiresAt: payload.exp
      });
    }

    // POST /auth/logout
    if (method === 'POST' && url.pathname === '/auth/logout') {
      const token = extractBearer(request);
      const payload = await verifyJwt(token, jwtSecret, nowSec);
      if (!payload) return jsonResp({ ok: false, error: 'invalid_token' }, 401);
      await kv.delete(`device:${payload.sub}:${payload.did}`);
      const list = (await getUserDevicesIndex(kv, payload.sub)).filter((id) => id !== payload.did);
      await kv.put(`user_devices:${payload.sub}`, JSON.stringify(list));
      return jsonResp({ ok: true });
    }

    // Admin endpoints
    if (url.pathname.startsWith('/admin/')) {
      if (adminSecret.length < 16 || !(await constantTimeEqualStr(extractBearer(request), adminSecret))) {
        return jsonResp({ ok: false, error: 'unauthorized' }, 401);
      }

      if (method === 'POST' && url.pathname === '/admin/users') {
        const parsed = await readJsonWithLimit(request);
        if (parsed.error) return jsonResp({ ok: false, error: parsed.error }, parsed.status);
        const u = String(parsed.data.username || '').trim().toLowerCase();
        if (!USERNAME_RE.test(u)) return jsonResp({ ok: false, error: 'invalid_username' }, 400);
        const existing = await getJson(kv, `user:${u}`);
        let passwordHash = parsed.data.passwordHash || existing?.passwordHash || '';
        if (typeof parsed.data.password === 'string' && parsed.data.password.length >= 8) {
          passwordHash = await hashPassword(parsed.data.password);
        }
        if (!passwordHash.startsWith('pbkdf2$')) {
          return jsonResp({ ok: false, error: 'password_or_hash_required_min_8' }, 400);
        }
        const allowedApps = Array.isArray(parsed.data.allowedApps)
          ? parsed.data.allowedApps.map(String).filter((a) => a === '*' || APP_ID_RE.test(a))
          : (existing?.allowedApps || ['*']);
        const maxDevices = Number.isInteger(parsed.data.maxDevices) && parsed.data.maxDevices > 0
          ? parsed.data.maxDevices
          : (existing?.maxDevices || DEFAULT_MAX_DEVICES);
        const nextVersion = (Number.isInteger(existing?.version) ? existing.version : 0) + (parsed.data.bumpVersion ? 1 : (existing ? 0 : 1));
        const userRecord = {
          username: u,
          passwordHash,
          allowedApps: allowedApps.length ? allowedApps : ['*'],
          maxDevices,
          disabled: Boolean(parsed.data.disabled),
          version: nextVersion,
          updatedAt: nowSec
        };
        await kv.put(`user:${u}`, JSON.stringify(userRecord));
        return jsonResp({ ok: true, username: u, maxDevices, allowedApps: userRecord.allowedApps, version: nextVersion, disabled: userRecord.disabled });
      }

      if (method === 'POST' && url.pathname === '/admin/revoke') {
        const parsed = await readJsonWithLimit(request);
        if (parsed.error) return jsonResp({ ok: false, error: parsed.error }, parsed.status);
        if (parsed.data.global === true) {
          const next = (await getGlobalVersion(kv)) + 1;
          await kv.put('meta:global_version', String(next));
          return jsonResp({ ok: true, globalVersion: next });
        }
        const u = String(parsed.data.username || '').trim().toLowerCase();
        if (!USERNAME_RE.test(u)) return jsonResp({ ok: false, error: 'invalid_username' }, 400);
        if (parsed.data.all === true) {
          const user = await getJson(kv, `user:${u}`);
          if (!user) return jsonResp({ ok: false, error: 'user_not_found' }, 404);
          user.version = (Number.isInteger(user.version) ? user.version : 1) + 1;
          await kv.put(`user:${u}`, JSON.stringify(user));
          const ids = await getUserDevicesIndex(kv, u);
          for (const id of ids) {
            await kv.delete(`device:${u}:${id}`);
          }
          await kv.put(`user_devices:${u}`, JSON.stringify([]));
          return jsonResp({ ok: true, username: u, revokedDevices: ids.length, userVersion: user.version });
        }
        const did = String(parsed.data.deviceId || '').trim();
        if (!DEVICE_ID_RE.test(did)) return jsonResp({ ok: false, error: 'invalid_device_id' }, 400);
        await kv.delete(`device:${u}:${did}`);
        const ids = (await getUserDevicesIndex(kv, u)).filter((id) => id !== did);
        await kv.put(`user_devices:${u}`, JSON.stringify(ids));
        return jsonResp({ ok: true, username: u, revokedDeviceId: did });
      }

      if (method === 'GET' && url.pathname === '/admin/devices') {
        const u = String(url.searchParams.get('username') || '').trim().toLowerCase();
        if (!USERNAME_RE.test(u)) return jsonResp({ ok: false, error: 'invalid_username' }, 400);
        const ids = await getUserDevicesIndex(kv, u);
        const devices = [];
        for (const id of ids) {
          const d = await getJson(kv, `device:${u}:${id}`);
          if (d) {
            devices.push({
              deviceId: d.deviceId,
              deviceName: d.deviceName,
              appId: d.appId,
              revoked: Boolean(d.revoked),
              createdAt: d.createdAt,
              lastSeenAt: d.lastSeenAt,
              refreshExpiresAt: d.refreshExpiresAt
            });
          }
        }
        return jsonResp({ ok: true, username: u, devices });
      }
    }

    return jsonResp({ ok: false, error: 'not_found' }, 404);
  };
}

export default {
  fetch: createAuthHandler()
};

// Export helpers for testing
export { bytesToBase64, bytesToBase64Url, base64UrlToBytes };
