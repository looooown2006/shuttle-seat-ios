const ALLOWED_HOSTS = ['pay.bucm.edu.cn', 'zhhq.bucm.edu.cn', 'pay.weixin.qq.com', 'payapp.weixin.qq.com', 'tenpay.com', 'weixin.qq.com'];
const TTL_SECONDS = 600;
const MAX_BODY_BYTES = 32768;
const MAX_URL_LENGTH = 4096;

function isTrustedPaymentUrl(raw) {
  if (typeof raw !== 'string' || !raw || raw.length > MAX_URL_LENGTH) return false;
  if (/[\u0000-\u0020\u007f]/.test(raw)) return false;
  try {
    const u = new URL(raw);
    if (u.protocol !== 'https:' || u.username || u.password || (u.port && u.port !== '443')) return false;
    const host = u.hostname.toLowerCase();
    return ALLOWED_HOSTS.some((h) => host === h || host.endsWith(`.${h}`));
  } catch {
    return false;
  }
}

function normalizeFormData(formData) {
  if (formData == null) return { ok: true, value: null };
  if (typeof formData !== 'object' || Array.isArray(formData)) return { ok: false, value: null };
  if (typeof formData.partnerid !== 'string' || typeof formData.jsonData !== 'string' || typeof formData.sign !== 'string') {
    return { ok: false, value: null };
  }
  if (!formData.partnerid.trim() || !formData.jsonData.trim() || !formData.sign.trim()) {
    return { ok: false, value: null };
  }
  return {
    ok: true,
    value: {
      partnerid: formData.partnerid,
      jsonData: formData.jsonData,
      sign: formData.sign
    }
  };
}

function parseStoredRecord(raw) {
  if (typeof raw !== 'string' || !raw) return null;
  let parsed;
  try {
    parsed = JSON.parse(raw);
  } catch {
    return null;
  }
  if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) return null;
  if (!isTrustedPaymentUrl(parsed.paymentUrl)) return null;
  const form = normalizeFormData(parsed.formData);
  if (!form.ok) return null;
  return { paymentUrl: parsed.paymentUrl, formData: form.value };
}

function escapeHtml(s) {
  return String(s ?? '').replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
}

function jsonResp(data, status = 200) {
  return Response.json(data, {
    status,
    headers: {
      'cache-control': 'no-store',
      'x-content-type-options': 'nosniff'
    }
  });
}

function htmlResp(status, html, extraHeaders = {}) {
  return new Response(html, {
    status,
    headers: {
      'content-type': 'text/html; charset=utf-8',
      'cache-control': 'no-store',
      'referrer-policy': 'no-referrer',
      'x-content-type-options': 'nosniff',
      'x-frame-options': 'DENY',
      ...extraHeaders
    }
  });
}

function emptyResp(status, extraHeaders = {}) {
  return new Response(null, {
    status,
    headers: {
      'content-type': 'text/html; charset=utf-8',
      'cache-control': 'no-store',
      'referrer-policy': 'no-referrer',
      'x-content-type-options': 'nosniff',
      'x-frame-options': 'DENY',
      ...extraHeaders
    }
  });
}

function pageHtml(title, body) {
  return `<!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><meta name="color-scheme" content="light dark"><title>${escapeHtml(title)}</title><style>:root{color-scheme:light dark;--bg:#f5f6f8;--card:#fff;--fg:#111827;--muted:#6b7280;--border:#e5e7eb;--btn:#07c160;--btn-active:#06ad56}@media(prefers-color-scheme:dark){:root{--bg:#0f1115;--card:#181b20;--fg:#f3f4f6;--muted:#9ca3af;--border:#2b303a}}*{box-sizing:border-box}body{margin:0;min-height:100vh;display:grid;place-items:center;padding:20px;background:var(--bg);color:var(--fg);font-family:-apple-system,BlinkMacSystemFont,"PingFang SC",sans-serif}main{width:100%;max-width:420px;background:var(--card);border:1px solid var(--border);border-radius:16px;padding:28px 22px;text-align:center}h2{margin:0 0 10px;font-size:20px;line-height:1.35}p{margin:0 0 22px;font-size:14px;line-height:1.6;color:var(--muted)}p:last-child{margin-bottom:0}button{width:100%;padding:14px 16px;font-size:17px;font-weight:600;background:var(--btn);color:#fff;border:0;border-radius:10px;cursor:pointer;-webkit-tap-highlight-color:transparent}button:active{background:var(--btn-active)}button:disabled{opacity:.65;cursor:default}</style><main>${body}</main>`;
}

async function constantTimeEqual(a, b) {
  const enc = new TextEncoder();
  const [ha, hb] = await Promise.all([
    crypto.subtle.digest('SHA-256', enc.encode(a)),
    crypto.subtle.digest('SHA-256', enc.encode(b))
  ]);
  const va = new Uint8Array(ha);
  const vb = new Uint8Array(hb);
  let diff = 0;
  for (let i = 0; i < va.length; i++) {
    diff |= va[i] ^ vb[i];
  }
  return diff === 0;
}

async function isAuthorized(request, env) {
  const secret = String(env?.RELAY_SECRET || '').trim();
  if (!secret) return false;
  const auth = (request.headers.get('authorization') || '').trim();
  const match = auth.match(/^Bearer\s+(.+)$/i);
  if (!match) return false;
  const token = match[1].trim();
  if (!token) return false;
  return constantTimeEqual(token, secret);
}

async function readTextWithLimit(request, maxBytes) {
  const contentLengthHeader = request.headers.get('content-length');
  if (contentLengthHeader != null) {
    const parsedLength = Number(contentLengthHeader);
    if (Number.isFinite(parsedLength) && parsedLength > maxBytes) {
      return { tooLarge: true, text: '' };
    }
  }
  if (!request.body) {
    const text = await request.text();
    if (new TextEncoder().encode(text).byteLength > maxBytes) {
      return { tooLarge: true, text: '' };
    }
    return { tooLarge: false, text };
  }
  const reader = request.body.getReader();
  const chunks = [];
  let total = 0;
  try {
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      total += value.byteLength;
      if (total > maxBytes) {
        try { await reader.cancel(); } catch {}
        return { tooLarge: true, text: '' };
      }
      chunks.push(value);
    }
  } finally {
    reader.releaseLock();
  }
  const combined = new Uint8Array(total);
  let offset = 0;
  for (const chunk of chunks) {
    combined.set(chunk, offset);
    offset += chunk.byteLength;
  }
  return { tooLarge: false, text: new TextDecoder('utf-8').decode(combined) };
}

function randomToken() {
  const bytes = new Uint8Array(24);
  crypto.getRandomValues(bytes);
  return btoa(String.fromCharCode(...bytes)).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
}

export default {
  async fetch(request, env) {
    const url = new URL(request.url);

    if (request.method === 'GET' && url.pathname === '/health') {
      return jsonResp({
        ok: true,
        kv: Boolean(env?.PAY_KV),
        authConfigured: Boolean(String(env?.RELAY_SECRET || '').trim())
      });
    }

    if (request.method === 'POST' && url.pathname === '/ping') {
      if (!(await isAuthorized(request, env))) {
        return jsonResp({ ok: false, error: 'unauthorized' }, 401);
      }
      if (!env?.PAY_KV) {
        return jsonResp({ ok: false, error: 'missing PAY_KV binding' }, 500);
      }
      return jsonResp({ ok: true });
    }

    if (request.method === 'POST' && url.pathname === '/create') {
      if (!(await isAuthorized(request, env))) {
        return jsonResp({ ok: false, error: 'unauthorized' }, 401);
      }
      if (!env?.PAY_KV) {
        return jsonResp({ ok: false, error: 'missing PAY_KV binding' }, 500);
      }
      const { tooLarge, text: rawBody } = await readTextWithLimit(request, MAX_BODY_BYTES);
      if (tooLarge) {
        return jsonResp({ ok: false, error: 'payload too large' }, 413);
      }
      let payload;
      try {
        payload = JSON.parse(rawBody);
      } catch {
        return jsonResp({ ok: false, error: 'invalid json' }, 400);
      }
      if (!payload || typeof payload !== 'object' || Array.isArray(payload) || !isTrustedPaymentUrl(payload.paymentUrl)) {
        return jsonResp({ ok: false, error: 'untrusted paymentUrl' }, 400);
      }
      const form = normalizeFormData(payload.formData);
      if (!form.ok) {
        return jsonResp({ ok: false, error: 'invalid formData' }, 400);
      }
      const token = randomToken();
      try {
        await env.PAY_KV.put(
          token,
          JSON.stringify({ paymentUrl: payload.paymentUrl, formData: form.value }),
          { expirationTtl: TTL_SECONDS }
        );
      } catch {
        return jsonResp({ ok: false, error: 'kv write failed' }, 500);
      }
      return jsonResp({ ok: true, url: `${url.origin}/pay/${token}`, expiresIn: TTL_SECONDS });
    }

    const match = url.pathname.match(/^\/pay\/([A-Za-z0-9_-]{20,64})\/?$/);
    if (match) {
      if (request.method !== 'GET' && request.method !== 'HEAD' && request.method !== 'POST') {
        return htmlResp(405, pageHtml('不支持的请求方式', '<h2>请求方式不受支持</h2><p>请直接点击支付交接链接打开。</p>'), {
          allow: 'GET, HEAD, POST'
        });
      }
      if (!env?.PAY_KV) {
        return request.method === 'HEAD' ? emptyResp(500) : htmlResp(500, '<h1>Missing PAY_KV</h1>');
      }
      const token = match[1];
      let raw;
      try {
        raw = await env.PAY_KV.get(token);
      } catch {
        return request.method === 'HEAD'
          ? emptyResp(500)
          : htmlResp(500, pageHtml('服务暂时不可用', '<h2>支付中转读取失败</h2><p>请稍后重试或返回班车预约 App 重新生成。</p>'));
      }
      const record = raw ? parseStoredRecord(raw) : null;
      if (!record) {
        if (raw && request.method !== 'HEAD') {
          try { await env.PAY_KV.delete(token); } catch {}
        }
        return request.method === 'HEAD'
          ? emptyResp(410)
          : htmlResp(410, pageHtml('支付链接已失效', '<h2>支付链接已过期或已使用</h2><p>请返回班车预约 App 重新生成。</p>'));
      }
      if (request.method === 'HEAD') {
        return emptyResp(200);
      }
      if (request.method === 'GET') {
        return htmlResp(200, pageHtml(
          '微信支付交接',
          `<h2>官方微信支付交接</h2><p>请在微信内点击下方按钮前往官方收银台，付款由你本人完成。</p><form method="post" action="/pay/${token}" onsubmit="var b=this.querySelector('button');if(b.disabled)return false;b.disabled=true;b.textContent='正在打开官方支付…';"><button type="submit">继续到官方微信支付</button></form>`
        ));
      }
      try {
        await env.PAY_KV.delete(token);
      } catch {
        return htmlResp(500, pageHtml('服务暂时不可用', '<h2>支付链接核销失败</h2><p>请返回班车预约 App 重新生成。</p>'));
      }
      const action = escapeHtml(record.paymentUrl);
      if (record.formData) {
        return htmlResp(200, pageHtml(
          '打开官方支付',
          `<p>正在打开官方支付页…</p><form id="f" method="post" action="${action}"><input type="hidden" name="partnerid" value="${escapeHtml(record.formData.partnerid)}"><input type="hidden" name="jsonData" value="${escapeHtml(record.formData.jsonData)}"><input type="hidden" name="sign" value="${escapeHtml(record.formData.sign)}"><noscript><button type="submit">继续前往官方支付页</button></noscript></form><script>document.getElementById('f').submit();</script>`
        ));
      }
      return htmlResp(200, `<!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><meta name="color-scheme" content="light dark"><meta http-equiv="refresh" content="0;url=${action}"><title>打开官方支付</title><p><a href="${action}">继续前往官方支付页</a></p>`);
    }

    return new Response(request.method === 'HEAD' ? null : 'Not Found', {
      status: 404,
      headers: {
        'cache-control': 'no-store',
        'x-content-type-options': 'nosniff'
      }
    });
  }
};
