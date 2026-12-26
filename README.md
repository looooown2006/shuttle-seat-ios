# 北中医工作台 iOS（ShuttleSeat）

纯 SwiftUI 实现的 iOS 16+ 校园工作台客户端，零第三方依赖。应用显示名称已升级为 **北中医工作台**，同时保留原 `PRODUCT_BUNDLE_IDENTIFIER`（`com.shuttleseat.ios`），**SideStore / AltStore 直接覆盖安装即可保留 Keychain 中已保存的会话、入校资料与预约订单**。

## 5-Tab 架构

1. **工作台**（`工作台`）：一键预约入校主卡、今日动态与快捷入口（班车 / 图书馆 / 计划与订单）、校园服务统一健康检测（WebVPN、班车官方、图书馆、办事大厅入校、支付中转、后台保活）。
2. **班车**（`班车`）：A/B 双账号免扩展隔离登录、路线/班次/实时座位查询、发车前 20 分钟定时抢座（提前 5 秒预检 + 250ms 轮询）、自动选座回退（`21/22` → `1/2` → 可排序偏好）、单/双账号顺序提交，以及内置 `WKWebView` + `pay.bucm.edu.cn` 手动支付交接（拉起本机微信/支付宝，绝不自动支付）。
3. **图书馆**（`图书馆`）：
   - **官方平面图与多区选座**：支持 2–5 层共 16 个区域的官方平面图缩放点选、列表筛选、收藏座位与当日占用时间轴。
   - **研讨间与同行人**：支持研讨间 / 静音仓 / 朗读亭预约，以及同行人搜索与常用联系人管理。
   - **北京时间 00:00 抢座与自动退阶**：支持次日/后天未开放时段的 `00:00` 定时计划（复用全局后台保活引擎），首选座被占时自动按同区最近距离与偏好列表退阶补位。
4. **计划与订单**（`计划与订单`）：统一管理班车待执行计划、待支付/历史班车订单，以及图书馆 00:00 抢座计划与历史执行记录。
5. **设置**（`设置`）：统一账号与凭证中心（WebVPN、访客会话、班车 A/B 账号）、后台防熄屏保活开关、默认选座偏好排序、支付中转服务配置与连通性测试。

## 统一认证与核心模块

- **WebVPN 统一认证**（`Sources/WebVPN/`）：支持 CAS 微信/企业微信扫码登录与隔离 `WKWebView` 网页登录，会话加密存入 Keychain，前台每 5 分钟自动保活刷新。扫码登录时同时保存 CAS TGC；`wengine_vpn_ticket` 到期后自动用 TGC 静默换取新票据（无需再扫码），图书馆 `ic-cookie` 与入校 `eai-sess` 随新 WebVPN 会话由 Wengine 重新绑定。若 CAS TGC 本身达到绝对 TTL，可在「设置 → CAS 自动重登（免扫码）」加密保存统一身份认证账号密码，自动重新登录 CAS 获取新 TGC。班车 `sid` 到期时使用同一 TGC 通过 CAS 服务票据 + 官方 `web.user.sso_login` 换取新 `sid`，不再需要班车微信扫码；返回身份与原账号绑定信息必须一致才会覆盖保存。
- **图书馆系统**（`Sources/Library/`）：内置 RSA-1024 + AES-128-CBC（ZeroPadding）官方加密协议、平面图坐标解析、占用冲突检测与同区就近退阶算法。
- **入校预约与快捷指令**（`Sources/CampusEntry/`）：对接办事大厅入校申请（`app_id=177`），支持直连与 WebVPN 自动回退、防同日同校区重复提交、多套入校资料 Keychain 加密存储；内置 Apple Shortcuts（`AppIntents`）「到达校园自动预约」自动化及 URL Scheme 兜底触发（`shuttleseat://campus-entry/book?campus=和平街`）。

> **iOS 系统限制说明**：存在待执行定时计划（班车发车前抢座或图书馆 00:00 抢座）时，建议开启应用内「后台防熄屏保活」并保持 App 在前台或锁屏前处于激活状态，避免系统挂起进程。

## 测试矩阵（XCTest，共 60 项零网络单元测试）

| 测试文件 | 用例数 | 覆盖范围 |
|---|---|---|
| `Tests/ShuttleSeatTests.swift` | 25 | 班车 `sid`/Cookie 解析、网关协议、座位排名与冲突回退、北京时间开放规则、双账号防重/顺序提交、本地/中转支付交接、服务健康检查 |
| `Tests/WebVPNTests.swift` | 9 | `WebVPNURLRewriter.encryptHost`（HAR 精确向量校验）、`proxyURL` 端口与参数校验、Cookie 合并、可信域名校验、`WebVPNStore` Keychain 存取与登出 |
| `Tests/LibraryCryptoAndRulesTests.swift` | 9 | `LibraryCrypto`（AES-128-CBC ZeroPadding、HAR RSA-1024 SPKI 公钥加密）、`LibraryOpeningRule`（北京时间前一日 `00:00`）、座位坐标解析、时间窗可用性、最近退阶排序 |
| `Tests/CampusEntryAndLibraryStoreTests.swift` | 8 | `CampusEntryClient` 表单与 Multipart 构建、多档案 Keychain 隔离（不落盘 PII）、同日防重复、`shuttleseat://` 深链解析、`LibraryClient` HTTP 日期/可重试冲突判定、`LibraryStore` 定时计划与保活联动 |
| `Tests/CASReauthTests.swift` | 9 | CAS 登录表单 DES 加密向量、登录页解析、班车 SSO `sid` 响应解析与表单编码 |

## 在 Windows 上零 Mac 云端打包 `.ipa`（GitHub Actions）

工作流 `.github/workflows/build-ios-ipa.yml` 会在每次推送到 `main`/`master` 或手动触发时自动执行：
`xcodegen generate` → iOS 模拟器 `ShuttleSeat` XCTest 门禁 → Release `iphoneos`（`arm64`）无签名编译 → 打包上传 `ShuttleSeat-unsigned.ipa`（产物名 `ShuttleSeat-iOS-IPA`）。

1. 推送代码到 GitHub 私有仓库 `main` 分支，等待 Actions 中 `Build iOS IPA` 完成。
2. 下载 `ShuttleSeat-iOS-IPA` 并解压得到 `ShuttleSeat-unsigned.ipa`。
3. 使用 **SideStore / AltStore**（推荐，同 Bundle ID `com.shuttleseat.ios` 直接覆盖升级，保留全部 Keychain 数据）或 Sideloadly 签名安装到 iPhone。

## Mac 本地编译与测试

```bash
brew install xcodegen
xcodegen generate
open ShuttleSeat.xcodeproj
```
