# 免费 Cloudflare Worker 公网支付中转（2 分钟网页部署，无需服务器）

用于把班车订单的 POST 支付表单变成一个 10 分钟一次性 HTTPS 链接，可直接发到自己或第二个人的手机微信点开付款。

## 网页 4 步部署
1. 登录 [dash.cloudflare.com](https://dash.cloudflare.com) → 左侧 **Workers & Pages** → **KV** → 点 **Create a namespace**，名字填 `PAY_KV`。
2. 回到 **Workers & Pages** → 点 **Create** → **Create Worker**，随便起名（如 `shuttle-pay`）→ **Deploy** → 点 **Edit code**，把本目录 `worker.js` 的内容全量粘贴覆盖后点 **Deploy**。
3. 进入该 Worker 的 **Settings**：
   - **Bindings** → Add **KV namespace**：Variable name 填 `PAY_KV`，选择刚才建的 `PAY_KV`。
   - **Variables and Secrets** → Add **Secret**：Name 填 `RELAY_SECRET`，Value 自己填一串随机密码（例如 `my-secret-2026`）。
4. 复制 Worker 的 HTTPS 地址（如 `https://shuttle-pay.你的子域.workers.dev`），打开 iPhone 上「班车预约」App → **设置** → **公网微信支付中转**，填入地址和刚才设的 `RELAY_SECRET` 即可。

> 若 `*.workers.dev` 在国内部分手机网络打不开，给该 Worker 绑定一个便宜自定义域名即可（仍免费、无需 VPS）。
