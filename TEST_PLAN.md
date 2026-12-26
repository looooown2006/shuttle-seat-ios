# 北中医工作台（ShuttleSeat iOS）— 测试计划与矩阵

## 概览

- **测试框架**：XCTest（iOS 16.0+，Swift 5.0）
- **当前状态**：5 个 XCTest 测试文件，共 **60 项零网络单元测试**，全部通过 `VaultStorage`、`MockURLProtocol` 与临时目录隔离，不触及真实 Keychain、用户数据或线上校园接口。
- **CI 门禁**：`.github/workflows/build-ios-ipa.yml` 在每次构建 IPA 前自动执行 `xcodegen generate` 与 iOS Simulator `xcodebuild test`（`-scheme ShuttleSeat`）。

---

## 单元测试矩阵（60 Tests）

### 1. `Tests/ShuttleSeatTests.swift`（25 Tests）
覆盖班车核心协议、调度、安全边界与支付交接：
- **会话与网关**：`testIsValidSidAcceptsLongJwtAndBase64TokensAndRejectsControlChars`、`testParseSessionInputSkipsEmptyCookieAndExtractsNestedUserInfoSid`、`testGatewayRejectsBooleanFloatAndMissingCodes`、`testGatewayEncodesPlusInSidRejectsNullMutatingBodyAndRelayEdgeCases`
- **座位解析与排序回退**：`testSeatParsingFollowsOfficialBookableContractAndStorySeq`、`testSeatRankingPrioritizes21_22Then1_2ThenCustomPreferencesAndRespectsBlocked`、`testEndToEndAutoSeatConflictFallbackBooksNextSeatAndSavesPayment`、`testManualSeatPreOccupiedAndConflictFallbackFollowsUserPreferenceOrder`
- **计划状态与双账号约束**：`testBeijingPlannedOpeningIs20MinutesBeforeDeparture`、`testCreatePlanRejectsSameOfficialUserInDualModeAndDuplicateActivePlan`、`testSwappedAccountOnSlotRefusesOldPlanExecution`、`testCrashRecoveryPreservesExistingUnknownAndSeparatesPreparingVsSubmitting`、`testUnknownTaskBlocksDuplicatePlanUntilAcknowledged`、`testClearHistoryPreservesActiveUnpaidAndUnknownRecords`、`testPlanStatusLabelsAndCountdownFormatting`、`testBackendSecurityDateAndManualBlockedSeatRegressions`
- **支付交接与服务健康**：`testBookFlagsMissingPaymentUrlAndUntrustedHostAndAcceptsOfficialShowselect`、`testLocalPaymentHandoffServerServesOneTimePostAndBlocksOtherPaths`、`testIssueWeChatHandoffURLUsesConfiguredPublicRelayAndRejectsOriginMismatch`、`testLocalPaymentHandoffServerHeadDoesNotConsumeToken`、`testLocalPaymentHandoffHTTPParserHandlesSplitReadsContentLengthAndMalformedInputs`、`testLocalPaymentHandoffServerTrailingSlashEscapingHeadLengthAndRestart`、`testPaymentRelayPingChecksAuthAndHandlesEmptyConfig`、`testRunServiceHealthCheckReportsHealthyAndFailedStates`、`testLocalHandoffChannelWorksEvenWhenRemoteRelayIsConfiguredAndFailing`

### 2. `Tests/WebVPNTests.swift`（9 Tests）
覆盖 WebVPN URL 加密重写、Cookie 处理、域名白名单与 `WebVPNStore`：
- `testEncryptHostMatchesExactHARTokens`（精确校验 `cas.bucm.edu.cn`、`kjyy.bucm.edu.cn`、`workflow.bucm.edu.cn` 的 HAR 加密 Token）
- `testProxyURLWithPortAndQueryEncoding`
- `testProxyURLRejectsInvalidHostsPortsSchemesPathsAndPercentEscapes`
- `testNormalizeCookieHeaderSanitizesDeduplicatesAndPreservesOrder`
- `testMergeCookiesUpdatesAppendsExpiresAndHandlesExpiresComma`
- `testIsAuthenticatedWebVPNURL`
- `testIsTrustedWebVPNLoginHost`
- `testWebVPNStoreSaveLoadUpdateAndLogout`（使用内存 `InMemoryWebVPNVault: VaultStorage`）
- `testWebVPNStoreReportsVaultSaveFailureWithoutMutatingState`

### 3. `Tests/LibraryCryptoAndRulesTests.swift`（9 Tests）
覆盖图书馆加密算法、北京时间开放规则与座位/退阶逻辑：
- `testGenerateAESKeyLengthAndAlphanumericCharset`
- `testEncryptSeatDevIdAndZeroPaddedDeterminismAndFormat`
- `testEncryptStringZeroPaddedRejectsInvalidAESKeyLength`
- `testStripSPKIHeaderToPKCS1AndEncryptAESKeyWithHARPublicKey`（使用 HAR RSA-1024 SPKI 公钥校验 128 字节 Base64 密文）
- `testOpeningDateForTargetDateMatchesBeijingMidnightPreviousDay`（验证目标日 `2026-12-14` 对应北京时间 `2026-12-13 00:00:00 +0800`）
- `testIsAlreadyOpenAndDateHelpers`
- `testLibrarySeatCoordinateParsing`
- `testLibrarySeatAvailabilityStatesAndBoundaryTouching`
- `testNearestFallbackSeatsOrdersByDistanceAndFiltersTakenOrConflicting`

### 4. `Tests/CampusEntryAndLibraryStoreTests.swift`（8 Tests）
覆盖入校预约、深链与 `LibraryStore` 计划状态管理：
- `testBuildFormDataJSONKeysOverridesPrefillFallbackAndValidation`
- `testBuildMultipartBodyFormat`
- `testCampusEntryStoreProfileCRUDAndKeychainIsolation`（验证档案仅保存在 `VaultStorage`，不写入磁盘记录文件）
- `testCampusEntryStoreSubmitDebounceAndRecordsDiskPrivacy`（验证同日防重复提交及磁盘脱敏）
- `testCampusEntryStoreDeepLinkParsing`（验证 `shuttleseat://campus-entry/book?campus=...` 合法与非法输入）
- `testLibraryClientParseHTTPDate`
- `testLibraryErrorIsRetryableSeatConflict`
- `testLibraryStoreScheduleCancelKeepAliveAndPersistence`（验证 `hasPendingScheduledPlan` 与 `onKeepAliveDemandChanged` 联动及持久化隔离）

### 5. `Tests/CASReauthTests.swift`（9 Tests）
覆盖无扫码自动重登基础：
- CAS 登录页 DES `strEnc` 两组官方向量（`username + password + lt`，key `1/2/3`）
- CAS 登录表单 `action` / `lt` / `execution` / `_eventId` 解析、HTML 实体解码与拒绝外部提交地址
- 班车 `web.user.sso_login` 响应：`body.sid`、`Set-Cookie: sid=...` 回退、`user_no` / 姓名身份字段、非 0 code 拒绝
- `application/x-www-form-urlencoded` 保留字符编码

---

## 隔离与安全测试策略

- **Keychain 隔离**：`WebVPNStore`、`CampusEntryStore`、`LibraryStore`、`BookingStore` 均通过 `VaultStorage` 协议注入内存 Stub，不污染本机或 CI Runner 的系统 Keychain。
- **网络隔离**：使用自定义 `URLProtocol`（如 `MockCampusURLProtocol`）拦截请求，零真实网络外连。
- **文件持久化隔离**：测试状态写入 `FileManager.default.temporaryDirectory` 下的独立临时目录并在 `tearDown` 清理，且校验磁盘 JSON 不包含 Cookie / Token / 明文证件号等敏感信息。

---

## 真机与 CI 回归检查清单

1. **CI 自动化检查**（`.github/workflows/build-ios-ipa.yml`）：
   - `xcodegen generate` 正确包含 `Sources/WebVPN`、`Sources/Library`、`Sources/CampusEntry`、`Sources/UI`、`Sources/Views` 与 `AppIntents.framework`。
   - `xcodebuild test` 在 `iphonesimulator` 上全部 51 项通过。
   - `xcodebuild build`（`Release` / `iphoneos` / `arm64` / 无签名）成功产出 `ShuttleSeat.app` 并打包 `ShuttleSeat-unsigned.ipa`。
2. **真机安装与升级验证**（SideStore / AltStore）：
   - 使用旧版 `com.shuttleseat.ios` 覆盖升级后，桌面显示名称更新为「北中医工作台」，原有班车账号与历史订单保留。
   - 分别验证 WebVPN 扫码/网页登录、图书馆平面图缩放与 00:00 计划、入校申请（含 Apple「快捷指令」到达触发与 `shuttleseat://campus-entry/book` 深链）、班车与支付拉起手势。
