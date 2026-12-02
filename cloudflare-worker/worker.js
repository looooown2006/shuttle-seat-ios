const ALLOWED_HOSTS = ['pay.bucm.edu.cn', 'zhhq.bucm.edu.cn', 'pay.weixin.qq.com', 'payapp.weixin.qq.com', 'tenpay.com', 'weixin.qq.com'];
const TTL_SECONDS = 600;

function isTrustedPaymentUrl(raw) {
  try {
    const u = new URL(raw);
    if (u.protocol !== 'https:' || u.username || u.password || (u.port && u.port !== '443')) return false;
    const host = u.hostname.toLowerCase();
    return ALLOWED_HOSTS.some((h) => host === h || host.endsWith(`.${h}`));
  } catch {
    return false;
  }
}

function escapeHtml(s) {
  return String(s ?? '').replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
}

function htmlResp(status, html) {
  return new Response(html, {
    status,
    headers: {
      'content-type': 'text/html; charset=utf-8',
      'cache-control': 'no-store',
      'referrer-policy': 'no-referrer',
      'x-content-type-options': 'nosniff'
    }
  });
}

function randomToken() {
  const bytes = new Uint8Array(24);
  crypto.getRandomValues(bytes);
  return btoa(String.fromCharCode(...bytes)).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
}

export default {
  async fetch(request, env) {
    const url = new URL(request.url);

    if (request.method === 'POST' && url.pathname === '/create') {
      const secret = String(env.RELAY_SECRET || '').trim();
      if (!secret || request.headers.get('authorization') !== `Bearer ${secret}`) {
        return Response.json({ ok: false, error: 'unauthorized' }, { status: 401 });
      }
      if (!env.PAY_KV) {
        return Response.json({ ok: false, error: 'missing PAY_KV binding' }, { status: 500 });
      }
      const rawBody = await request.text();
      if (rawBody.length > 32768) {
        return Response.json({ ok: false, error: 'payload too large' }, { status: 413 });
      }
      let payload;
      try { payload = JSON.parse(rawBody); } catch { return Response.json({ ok: false, error: 'invalid json' }, { status: 400 }); }
      if (!isTrustedPaymentUrl(payload?.paymentUrl)) {
        return Response.json({ ok: false, error: 'untrusted paymentUrl' }, { status: 400 });
      }
      let normalizedForm = null;
      if (payload.formData != null) {
        const f = payload.formData;
        if (typeof f !== 'object' || !String(f.partnerid || '').trim() || !String(f.jsonData || '').trim() || !String(f.sign || '').trim()) {
          return Response.json({ ok: false, error: 'invalid formData' }, { status: 400 });
        }
        normalizedForm = { partnerid: String(f.partnerid), jsonData: String(f.jsonData), sign: String(f.sign) };
      }
      const token = randomToken();
      await env.PAY_KV.put(token, JSON.stringify({ paymentUrl: payload.paymentUrl, formData: normalizedForm }), { expirationTtl: TTL_SECONDS });
      return Response.json({ ok: true, url: `${url.origin}/pay/${token}`, expiresIn: TTL_SECONDS });
    }

    const match = url.pathname.match(/^\/pay\/([A-Za-z0-9_-]{20,64})$/);
    if (match && (request.method === 'GET' || request.method === 'POST')) {
      if (!env.PAY_KV) return htmlResp(500, '<h1>Missing PAY_KV</h1>');
      const token = match[1];
      const raw = await env.PAY_KV.get(token);
      if (!raw) {
        return htmlResp(410, '<!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>支付链接已失效</title><main style="font-family:-apple-system,sans-serif;padding:28px"><h2>支付链接已过期或已使用</h2><p>请返回班车预约 App 重新生成。</p></main>');
      }
      if (request.method === 'GET') {
        return htmlResp(200, `<!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>微信支付交接</title><main style="font-family:-apple-system,sans-serif;max-width:480px;margin:36px auto;padding:0 20px;text-align:center"><h2>官方微信支付交接</h2><p style="color:#666">请在微信内点击下方按钮前往官方收银台，付款由你本人确认。</p><form method="post" action="${escapeHtml(url.pathname)}" onsubmit="var b=this.querySelector('button');if(b.disabled)return false;b.disabled=true;b.textContent='正在打开官方支付…';"><button type="submit" style="width:100%;padding:14px;font-size:17px;background:#07c160;color:#fff;border:0;border-radius:8px">继续到官方微信支付</button></form></main>`);
      }
      await env.PAY_KV.delete(token);
      const { paymentUrl, formData } = JSON.parse(raw);
      if (!isTrustedPaymentUrl(paymentUrl)) {
        return htmlResp(400, '<!doctype html><meta charset="utf-8"><title>无效支付目标</title><p>Invalid payment target</p>');
      }
      const action = escapeHtml(paymentUrl);
      if (formData?.partnerid && formData?.jsonData && formData?.sign) {
        return htmlResp(200, `<!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>打开官方支付</title><main style="font-family:-apple-system,sans-serif;padding:28px;text-align:center"><p>正在打开官方支付页…</p><form id="f" method="post" action="${action}"><input type="hidden" name="partnerid" value="${escapeHtml(formData.partnerid)}"><input type="hidden" name="jsonData" value="${escapeHtml(formData.jsonData)}"><input type="hidden" name="sign" value="${escapeHtml(formData.sign)}"></form><script>document.getElementById('f').submit();</script></main>`);
      }
      return htmlResp(200, `<!doctype html><meta charset="utf-8"><meta http-equiv="refresh" content="0;url=${action}"><p><a href="${action}">继续前往官方支付页</a></p>`);
    }

    return new Response('Not Found', { status: 404 });
  }
};
