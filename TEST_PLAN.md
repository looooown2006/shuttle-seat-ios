# ShuttleSeat iOS — Test-Driven Development Plan

## Overview
Current state: **0 tests, 0% coverage**  
Target: **80%+ coverage**, prioritizing critical business logic  
Test framework: **XCTest** (native iOS)  
Structure: Unit → Integration → E2E

---

## Phase 1: Unit Tests (Foundations)

### 1.1 SeatRanking (Algorithmic Core)
**File**: `Tests/SeatRankingTests.swift`  
**Risk**: High — affects all seat selection outcomes  
**Tests**:

| Test Name | Input | Expected | Edge Case |
|-----------|-------|----------|-----------|
| `test_matches_largeSpace` | Seat 21/22 | matches(.largeSpace) → true | Seat 20/23 → false |
| `test_matches_frontRow` | Seat 1/2 | matches(.frontRow) → true | Seat 3+ → false |
| `test_matches_window` | isWindow=true | matches(.window) → true | isWindow=false → false |
| `test_matches_aisle` | isAisle=true | matches(.aisle) → true | isAisle=false → false |
| `test_matches_door` | nearDoor=true | matches(.door) → true | nearDoor=false → false |
| `test_matches_emergencyExit` | nearEmergencyExit=true | matches(.emergencyExit) → true | else → false |
| `test_matches_random` | any seat | matches(.random) → always true | — |
| `test_rankSeats_manual_mode` | Plan w/ .manual + seats [5, 7] | Returns [5, 7] in order | Manual seat not in list → empty |
| `test_rankSeats_auto_mode_prefers_largeSpace` | Plan w/ .auto, seat 21/22 available | Rank 21 → 22 → others | Only seat 20 available → not ranked |
| `test_rankSeats_auto_mode_prefers_frontRow` | Plan w/ .auto, seat 1/2 available | Rank 1 → 2 | No front row → next pref |
| `test_rankSeats_respects_blockedSeqs` | blockedSeqs=[5], seat 5 available | Seat 5 not in result | blockedSeqs=[] → seat 5 included |
| `test_rankSeats_no_duplicates` | 50 seats, rank 10 | All returned seats unique | 100 seats, return 100 unique |
| `test_rankSeats_respects_unavailable` | available=false | Seat not ranked | available=true → ranked |
| `test_rankSeats_preference_order_custom` | Plan w/ prefs [.aisle, .window] | .largeSpace, .frontRow, .aisle, .window, .random | Missing prefs → auto-added |
| `test_rankSeats_random_preference_shuffles` | Plan w/ .random pref, run 3x | Different orders (statistically) | Small sample may not vary |
| `test_rankSeats_empty_seats` | seats=[] | Returns [] | — |
| `test_rankSeats_all_blocked` | All seats in blockedSeqs | Returns [] | — |
| `test_isSeatConflict_booked_keyword` | error msg "已被预约" | true | error msg "other" → false |
| `test_isSeatConflict_unavailable_keyword` | error msg "不可用" | true | — |
| `test_isSeatConflict_unicode_keywords` | error msg "占" | true | — |
| `test_isSeatConflict_english_keywords` | error msg "booked" | true | — |
| `test_isSeatConflict_case_insensitive` | error msg "BOOKED" | true | — |
| `test_isSeatConflict_resultUnknown_always_false` | GatewayError w/ resultUnknown=true | false | Prevents false conflict detection |

**Coverage target**: 100% of SeatRanking

---

### 1.2 OfficialClient — Session & Cookie Parsing
**File**: `Tests/OfficialClientSessionTests.swift`  
**Risk**: High — security-critical credential handling  
**Tests**:

| Test Name | Input | Expected | Edge Case |
|-----------|-------|----------|-----------|
| `test_parseSessionInput_bare_sid` | "abc123xyz" | OfficialSession(sid: "abc123xyz", cookie: "sid=abc123xyz") | No equals sign |
| `test_parseSessionInput_full_cookie` | "sid=abc123; Path=/; Domain=.example.com" | Extracts sid=abc123, full cookie string | Multiple cookies |
| `test_parseSessionInput_cookie_prefix_case_insensitive` | "COOKIE: sid=abc" | Removes prefix, parses | "cookie:" → same |
| `test_parseSessionInput_whitespace_trimmed` | "  sid=abc  " | Parses correctly | Leading/trailing spaces |
| `test_parseSessionInput_empty_throws` | "" | GatewayError | "   " (only whitespace) |
| `test_parseSessionInput_no_equals_treated_as_sid` | "longhexstring" | OfficialSession(sid: "longhexstring", ...) | No kv pairs → treat as sid |
| `test_parseSessionInput_multiple_semicolons` | "a=1;;b=2" | Skips empty, parses valid | Edge case handling |
| `test_parseSessionInput_no_sid_throws` | "user_info={}; other=val" | GatewayError("未找到官方 sid") | Missing sid |
| `test_extractSid_from_direct_sid` | {sid: "abc123"} | "abc123" | Direct lookup |
| `test_extractSid_from_user_info_json` | {user_info: "{\\"sid\\":\\"abc123\\"}"} | "abc123" | URL-encoded JSON in cookie |
| `test_extractSid_from_user_info_percent_encoded` | {user_info: "%7B%22sid%22%3A%22abc123%22%7D"} | "abc123" | Multiple decoding layers |
| `test_extractSid_from_user_info_quoted` | {user_info: "\\\"{\\"sid\\":\\"abc123\\"}\\\"" } | "abc123" | Quoted JSON |
| `test_extractSid_missing_sid_returns_nil` | {other: "val"} | nil | — |
| `test_extractSid_empty_sid_returns_nil` | {sid: ""} | nil | Treats empty as missing |
| `test_extractSid_malformed_json_returns_nil` | {user_info: "not json"} | nil | Graceful fallback |
| `test_parseSessionInput_special_chars_preserved` | "sid=abc%20def; other=val%3D1" | Preserves encoded chars in cookie | URL chars safe |

**Coverage target**: 100% of session parsing

---

### 1.3 OfficialClient — URL & Payment Validation
**File**: `Tests/OfficialClientPaymentTests.swift`  
**Risk**: Medium-High — prevents phishing/fraud  
**Tests**:

| Test Name | Input | Expected | Edge Case |
|-----------|-------|----------|-----------|
| `test_isTrustedPaymentURL_bucm_edu_cn` | "https://pay.bucm.edu.cn/path" | true | Exact match |
| `test_isTrustedPaymentURL_subdomain_bucm` | "https://pay.bucm.edu.cn/path" | true | Wildcard subdomain |
| `test_isTrustedPaymentURL_weixin_qq_com` | "https://pay.weixin.qq.com/" | true | WeChat trusted host |
| `test_isTrustedPaymentURL_tenpay_com` | "https://tenpay.com/api" | true | Tenpay trusted |
| `test_isTrustedPaymentURL_untrusted_host` | "https://evil.com/pay" | false | Not in whitelist |
| `test_isTrustedPaymentURL_http_not_https` | "http://pay.bucm.edu.cn" | false | Requires HTTPS |
| `test_isTrustedPaymentURL_with_port_443` | "https://pay.bucm.edu.cn:443/api" | true | Standard port OK |
| `test_isTrustedPaymentURL_with_port_8443` | "https://pay.bucm.edu.cn:8443/api" | false | Non-standard port blocked |
| `test_isTrustedPaymentURL_with_userinfo` | "https://user:pass@pay.bucm.edu.cn" | false | Credentials in URL blocked |
| `test_isTrustedPaymentURL_case_insensitive` | "HTTPS://PAY.BUCM.EDU.CN/API" | true | Case normalized |
| `test_isTrustedPaymentURL_nil_input` | nil | false | Nil handled |
| `test_isTrustedPaymentURL_invalid_url` | "not-a-url" | false | Parsing fails → false |
| `test_paymentNeedsGatewayFields_showselect_path` | "https://pay.bucm.edu.cn/paypreservice/showselect" | true | Exact match |
| `test_paymentNeedsGatewayFields_showselect_trailing_slash` | "https://pay.bucm.edu.cn/paypreservice/showselect/" | true | Trailing slash OK |
| `test_paymentNeedsGatewayFields_case_insensitive` | "https://pay.bucm.edu.cn/PAYPRESERVICE/SHOWSELECT" | true | Case normalized |
| `test_paymentNeedsGatewayFields_other_host` | "https://zhhq.bucm.edu.cn/paypreservice/showselect" | false | Wrong host |
| `test_paymentNeedsGatewayFields_other_path` | "https://pay.bucm.edu.cn/other/path" | false | Wrong path |
| `test_paymentNeedsGatewayFields_invalid_url` | "malformed" | false | Invalid URL |

**Coverage target**: 100% of payment validation

---

### 1.4 KeychainStore
**File**: `Tests/KeychainStoreTests.swift`  
**Risk**: Medium — data integrity & security  
**Tests**:

| Test Name | Input | Expected | Edge Case |
|-----------|-------|----------|-----------|
| `test_save_codable_object` | OfficialSession(...) | Saves & retrievable | Valid object |
| `test_load_returns_object` | Saved OfficialSession | Loaded object == original | Round-trip |
| `test_load_nonexistent_returns_nil` | Key never saved | nil | — |
| `test_delete_removes_item` | Save, delete, load | nil | Idempotent delete |
| `test_save_overwrites_previous` | Save A, save B w/ same key | Load → B | Update behavior |
| `test_save_struct_roundtrip` | AccountRecord | Encode → save → load → decode == original | Preserves all fields |
| `test_load_wrong_type_returns_nil` | Save OfficialSession, load as AccountRecord | nil | Type mismatch |
| `test_load_corrupted_data_returns_nil` | Corrupt stored data, load | nil | Graceful fail |
| `test_keychain_service_isolation` | Same key, different services | Each isolated | No cross-service pollution |

**Coverage target**: 100% of KeychainStore

---

### 1.5 BeijingTime Timezone
**File**: `Tests/BeijingTimeTests.swift`  
**Risk**: Medium — timezone bugs cause missed bookings  
**Tests**:

| Test Name | Input | Expected | Edge Case |
|-----------|-------|----------|-----------|
| `test_todayString_beijing_midnight` | Date 2024-01-01 00:00:00 UTC (08:00 BJ) | "2024-01-01" | Midnight UTC = 8am Beijing |
| `test_todayString_beijing_eod` | Date 2024-01-01 15:59:59 UTC (23:59 BJ) | "2024-01-01" | Before Beijing midnight |
| `test_todayString_beijing_next_day` | Date 2024-01-01 16:00:00 UTC (00:00 BJ next) | "2024-01-02" | After Beijing midnight |
| `test_formatDateTime_valid_date` | Date("2024-01-01T12:00:00") | "01-01 12:00:00" | Beijing timezone applied |
| `test_formatDateTime_nil_date` | nil | "未记录" | Nil handling |
| `test_plannedOpeningDate_20min_before_departure` | date="2024-01-01", depart="10:00:00" | 09:40:00 on 2024-01-01 | -20 min exactly |
| `test_plannedOpeningDate_with_seconds` | date="2024-01-01", depart="10:00:30" | 09:40:30 | Seconds preserved |
| `test_plannedOpeningDate_invalid_date_returns_nil` | date="invalid", depart="10:00" | nil | Validation |
| `test_plannedOpeningDate_invalid_time_returns_nil` | date="2024-01-01", depart="invalid" | nil | — |
| `test_plannedOpeningDate_midnight` | date="2024-01-01", depart="00:00" | 2023-12-31 23:40 | Previous day |
| `test_plannedOpeningDate_with_whitespace` | date=" 2024-01-01 ", depart=" 10:00 " | Trims & parses | Robustness |

**Coverage target**: 100% of BeijingTime

---

### 1.6 Models — Enums & Value Objects
**File**: `Tests/ModelsTests.swift`  
**Risk**: Low-Medium — data integrity  
**Tests**:

| Test Name | Input | Expected | Coverage |
|-----------|-------|----------|----------|
| `test_seatPreference_codable_roundtrip` | All cases | Encode → decode == original | Serialization |
| `test_seatPreference_isFixed_property` | .largeSpace, .frontRow | true; others → false | Property logic |
| `test_bookingMode_title_property` | .single, .dual | "单账号", "双账号协同" | Display text |
| `test_seatSelectionMode_title` | .manual, .auto | "手动选座", "自动选座" | Display text |
| `test_planStatus_codable_all_cases` | SCHEDULED, RUNNING, etc. | All encode/decode | Full enum |
| `test_taskStatus_label_property` | .running, .failed, etc. | Correct Chinese label | UI display |
| `test_orderStatus_label_property` | .success, .failed, etc. | Correct label | UI display |
| `test_routeshift_statustext_blocked` | canBook=false | "官方已禁用" | Status derivation |
| `test_routeshift_statustext_booked_up` | shiftBookedUp=true | "已约满" | — |
| `test_seatinfo_identifiable` | SeatInfo(...) | id == seq | Conformance |
| `test_accountrecord_equatable` | Two records w/ same id | Equal | Conformance |
| `test_bookingplan_identifiable` | BookingPlan(...) | id present & unique | — |

**Coverage target**: 90%+ of Models

---

## Phase 2: Integration Tests

### 2.1 OfficialClient — Gateway & HTTP
**File**: `Tests/OfficialClientGatewayTests.swift`  
**Risk**: High — API communication critical  
**Tests**:

| Test Name | Setup | Verify | Error Scenario |
|-----------|-------|--------|-----------------|
| `test_gateway_success` | Mock URLSession returns {code: 0, body: {...}} | Parses & returns body | — |
| `test_gateway_error_code_nonzero` | Mock returns {code: 1, message: "error"} | Throws GatewayError with message | — |
| `test_gateway_timeout` | Mock raises NSURLErrorTimedOut | Throws retryable error | Timeout handling |
| `test_gateway_http_500` | Mock returns HTTP 500 | Throws retryable error | Server error |
| `test_gateway_http_429` | Mock returns HTTP 429 | Throws retryable error | Rate limit |
| `test_gateway_invalid_json` | Mock returns invalid JSON | Throws GatewayError | Parsing error |
| `test_gateway_session_expired_html` | Mock returns HTML login page | Throws "会话已过期" | Session detection |
| `test_gateway_mutating_timeout` | POST-like gateway call times out | resultUnknown=true | Mutation safety |
| `test_gateway_includes_sid_param` | Gateway call | Request includes sid=... query | Auth |
| `test_gateway_includes_cookie_header` | Gateway call | Request includes Cookie header | Auth |
| `test_fetchUserInfo_success` | Mock gateway returns {user_no, real_name, phone} | Returns AccountRecord | — |
| `test_fetchUserInfo_missing_userNo` | Mock gateway returns {real_name: "..."} | Throws error | Validation |
| `test_fetchSeats_full_response` | Mock returns row_list w/ seats | Returns [SeatInfo] | — |
| `test_fetchSeats_parses_window_seat` | left side, last index → isWindow=true | Correctly identified | Seat type |
| `test_fetchSeats_parses_aisle_seat` | left side, first index → isAisle=true | Correctly identified | — |
| `test_fetchSeats_multi_story` | story_count=2 | Includes story info in desc | Multi-level vehicle |

**Coverage target**: 90% of OfficialClient (excluding UI sheets)

---

### 2.2 BookingStore — Plan Lifecycle
**File**: `Tests/BookingStoreTests.swift`  
**Risk**: Critical — entire booking flow  
**Tests**:

| Test Name | Setup | Verify | Fail Condition |
|-----------|-------|--------|-----------------|
| `test_createPlan_single_mode_validation` | Valid accountA, route | Plan created & saved | Missing accountA → error |
| `test_createPlan_dual_mode_validation` | accountA, accountB, route | Dual plan created | accountB not logged in → error |
| `test_createPlan_manual_seat_selection_validation` | Manual mode, manualSeatA provided | Plan includes manualSeats | Missing manualSeatA → error |
| `test_createPlan_manual_different_seats_dual` | Dual mode, seatA ≠ seatB | Plan saved | seatA == seatB → error |
| `test_createPlan_calculates_preflightAt` | Plan created | preflightAt = officialOpenAt - 5s | — |
| `test_createPlan_state_persisted` | Create plan | Plan appears in plans array | Persistence |
| `test_logout_removes_session` | Logged in account | After logout, session=nil | — |
| `test_saveLogin_fetches_user_info` | Mock gateway returns user info | Account saved w/ displayName | — |
| `test_executePlan_booking_window_waiting` | Booking not yet open (now < officialOpenAt) | Plan status = scheduled, retries later | — |
| `test_executePlan_booking_window_open_auto_mode` | Window open, auto mode, seats available | Submits booking, creates OrderRecord | — |
| `test_executePlan_seat_conflict_fallback` | Auto mode, first seat conflicts, 2nd available | Retries w/ 2nd seat | Fallback logic |
| `test_executePlan_dual_account_success` | Two accounts, both succeed | Task.status = paymentPending | — |
| `test_executePlan_partial_success` | Dual mode, one account fails | Task.status = partialPaymentPending | Partial state |
| `test_executePlan_payment_handoff_saved` | Booking returns paymentUrl & formData | PaymentHandoffData saved to keychain | Payment data |
| `test_executePlan_session_missing_abort` | Account logged out before execution | Plan fails w/ "会话缺失" | Session loss |
| `test_executePlan_seat_mismatch_abort` | Manual mode, seat.seq not in route | Plan fails | Seat validation |

**Coverage target**: 85% of BookingStore

---

## Phase 3: E2E Tests (Critical Flows)

### 3.1 Dual-Account Booking Flow
**File**: `Tests/E2EDualAccountBookingTests.swift` (UI + Playwright)  
**Risk**: Critical — primary use case  
**Flow**:

```
1. Login account A (mock web sheet)
2. Verify session stored in keychain
3. Login account B (mock web sheet)
4. Select route → verify available seats fetched
5. Select manual seats for A & B
6. Create dual booking plan
7. Wait for official open time
8. Auto-submit bookings
9. Verify both orders created
10. Verify payment handoff data ready
11. Navigate to payment (mock URL)
12. Verify success confirmation
```

**Assertions**:
- Both seats reserved
- Task.status = paymentPending
- OrderRecords saved
- State persisted across app restart

---

### 3.2 Seat Conflict & Fallback
**File**: `Tests/E2ESeatConflictTests.swift`  
**Risk**: High — common race condition  
**Flow**:

```
1. Create auto booking plan w/ .window preference
2. Fetch seats → seat 10 (window) available
3. Submit booking for seat 10 → conflict error
4. App detects conflict (isSeatConflict)
5. Re-fetch seats → seat 10 occupied, seat 11 (window) available
6. Fallback: auto-submit seat 11
7. Verify order succeeds w/ seat 11
```

**Assertions**:
- OrderRecord.selectionReason includes "(冲突回退)"
- Order status = success

---

## Phase 4: Test Infrastructure

### 4.1 Project Structure
```
Tests/
├── Unit/
│   ├── SeatRankingTests.swift
│   ├── OfficialClientSessionTests.swift
│   ├── OfficialClientPaymentTests.swift
│   ├── KeychainStoreTests.swift
│   ├── BeijingTimeTests.swift
│   └── ModelsTests.swift
├── Integration/
│   ├── OfficialClientGatewayTests.swift
│   ├── BookingStoreTests.swift
│   └── Mocks/
│       ├── MockURLSession.swift
│       ├── MockURLSessionDataTask.swift
│       └── MockGatewayResponses.swift
├── E2E/
│   ├── DualAccountBookingTests.swift
│   └── SeatConflictTests.swift
└── Helpers/
    ├── TestData.swift (factory methods)
    └── XCTestExtensions.swift
```

### 4.2 Mocking Strategy
- **URLSession**: Mock for OfficialClient HTTP tests
- **KeychainStore**: Can test against real keychain (uses isolated service key)
- **NotificationCenter**: Mock for notification assertions
- **FileManager**: Mock for state persistence tests
- **Timer/Date**: Inject for scheduler tests

### 4.3 Coverage Verification
```bash
xcodebuild test \
  -scheme ShuttleSeat \
  -enableCodeCoverage YES \
  -resultBundlePath build/coverage

xcrun xccov view build/coverage.xcresult --report --json > coverage.json
```

---

## Execution Order & Milestones

| Phase | Files | Duration | Coverage |
|-------|-------|----------|----------|
| 1a | SeatRanking | 1 day | 100% |
| 1b | OfficialClient Session/Payment | 1.5 days | 100% |
| 1c | KeychainStore + BeijingTime | 1 day | 100% |
| 1d | Models | 0.5 day | 90% |
| **Phase 1 Checkpoint** | — | 4 days | ~95% unit |
| 2a | OfficialClient Gateway (mocked) | 1.5 days | 90% |
| 2b | BookingStore Plan Lifecycle | 2 days | 85% |
| **Phase 2 Checkpoint** | — | 3.5 days | ~88% integration |
| 3a | Dual-account E2E | 1 day | Critical flow |
| 3b | Seat conflict E2E | 0.5 day | Fallback flow |
| **Final Checkpoint** | — | 1.5 days | **80%+ overall** |
| **Total** | — | **9 days** | — |

---

## Success Criteria

- [ ] All unit test files run & pass
- [ ] All integration test files run & pass
- [ ] E2E critical flows execute successfully
- [ ] Overall coverage ≥ 80% (branches, statements, functions)
- [ ] No hardcoded test data (use factories)
- [ ] All mocks isolated (no cross-test pollution)
- [ ] CI/CD pipeline runs tests on PR
- [ ] Coverage report generated & tracked

---

## Notes

1. **Security**: KeychainStore tests use isolated service key; safe to run on CI.
2. **Timezone**: All time calculations use `BeijingTime.timeZone`; tests must verify Asia/Shanghai.
3. **Payment**: URL validation is *defensive* only; actual payment flow mocked (requires separate PCI approval).
4. **State Persistence**: Tests use temp file paths; cleaned up per-test.
5. **Concurrency**: `@MainActor` required for BookingStore; tests use `await` & XCTestExpectation.
