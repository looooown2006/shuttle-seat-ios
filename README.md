# Shuttle Seat iOS（独立运行版，完全脱离电脑）

纯 SwiftUI 实现的 iOS 16+ 班车预约客户端，零第三方依赖，内置：

- **免扩展隔离登录**：`WKWebView` + `WKWebsiteDataStore.nonPersistent()`，A/B 双账号互不串号，登录成功后自动读取官方 Cookie 加密存入 iOS Keychain；同时支持手动粘贴 Cookie / `sid`。
- **完整官方协议对齐**：
  - 路线/班次/实时座位查询（`bookable == 1` 可选，`2` 已占）
  - 北京时间发车前 20 分钟开放、提前 5 秒预检、开放后 250ms 轮询等待官方 `OPEN`
  - 自动选座回退顺序：固定优先 `21/22` → `1/2` → 可拖拽排序的靠窗/靠过道/靠车门/靠安全出口/随机空座；下单座位冲突自动刷新回退
  - 单账号 / 双账号顺序提交（不同 `seat_seq`），不并发抢座
- **手机端直接支付交接**：确认后在内置 `WKWebView` 以 POST 方式提交 `partnerid` / `jsonData` / `sign` 到 `pay.bucm.edu.cn`，自动拦截 `weixin://` / `alipay://` 拉起本机微信或支付宝手动付款（绝不自动支付）。
- **前台防锁屏与提前提醒**：存在待执行计划时自动开启防锁屏常亮，并在开放前 3 分钟推送本地通知提醒打开 App。

> **iOS 系统限制说明**：iOS 切后台约 30 秒后会挂起进程，无法在熄屏后台做毫秒级定时轮询。收到开放前 3 分钟通知后，打开本 App 保持亮屏等待即可。

## 在 Windows 上零 Mac 云端打包 `.ipa`（GitHub Actions）

1. 在 GitHub 新建一个仓库（**私有仓库即可**）。
2. 在本目录 `F:\shuttle-seat-ios` 执行：

```powershell
git init
git add .
git commit -m "init ios shuttle seat app"
git branch -M main
git remote add origin https://github.com/<你的用户名>/<你的仓库名>.git
git push -u origin main
```

3. 打开 GitHub 仓库 → **Actions** → 等待 `Build iOS IPA`（约 2~3 分钟）完成 → 下载产物 `ShuttleSeat-iOS-IPA`，解压得到 `ShuttleSeat-unsigned.ipa`。
4. 安装到 iPhone：
   - **SideStore / AltStore**（推荐）：直接导入 `.ipa` 使用免费 Apple ID 签名安装（SideStore 支持手机 Wi-Fi 7 天内一键续签，无需连电脑）。
   - **Sideloadly / 个人签名证书**：选择 `ShuttleSeat-unsigned.ipa` 签名安装即可。

## 有 Mac 本地编译

```bash
brew install xcodegen
xcodegen generate
open ShuttleSeat.xcodeproj
```
