import AppIntents
import Foundation
import UserNotifications

enum CampusLocationIntentOption: String, AppEnum {
    case allCampuses
    case hepingjie
    case liangxiang
    case wangjing
    case hepingjieAndLiangxiang
    case hepingjieAndWangjing
    case liangxiangAndWangjing

    static var typeDisplayRepresentation: TypeDisplayRepresentation = "校区"

    static var caseDisplayRepresentations: [CampusLocationIntentOption: DisplayRepresentation] = [
        .allCampuses: "全部三校区",
        .hepingjie: "和平街校区",
        .liangxiang: "良乡校区",
        .wangjing: "望京校区",
        .hepingjieAndLiangxiang: "和平街 + 良乡",
        .hepingjieAndWangjing: "和平街 + 望京",
        .liangxiangAndWangjing: "良乡 + 望京"
    ]

    var campusLocations: [CampusLocation] {
        switch self {
        case .allCampuses: return CampusLocation.allCases
        case .hepingjie: return [.hepingjie]
        case .liangxiang: return [.liangxiang]
        case .wangjing: return [.wangjing]
        case .hepingjieAndLiangxiang: return [.hepingjie, .liangxiang]
        case .hepingjieAndWangjing: return [.hepingjie, .wangjing]
        case .liangxiangAndWangjing: return [.liangxiang, .wangjing]
        }
    }
}

struct BookCampusEntryIntent: AppIntent {
    static var title: LocalizedStringResource = "预约今日入校"
    static var description = IntentDescription("使用已保存的资料预约今日入校。")
    static var openAppWhenRun: Bool = false

    @Parameter(title: "校区")
    var campus: CampusLocationIntentOption?

    @Parameter(title: "资料名称")
    var profileName: String?

    @Parameter(title: "强制重复预约", default: false)
    var forceRepeat: Bool

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard AppAuthStore.isPersistedSessionUnlocked() else {
            return .result(dialog: "请先打开应用完成登录。")
        }
        let store = CampusEntryIntentBridge.shared.resolvedStore()
        let requestedName = profileName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let profile: CampusEntryProfile?

        if requestedName.isEmpty {
            profile = store.defaultProfile
        } else {
            let labelMatches = store.profiles.filter { $0.label == requestedName }
            let matches = labelMatches.isEmpty
                ? store.profiles.filter { $0.name == requestedName }
                : labelMatches
            guard matches.count == 1 else {
                let message = matches.isEmpty
                    ? "未找到指定资料，请在应用内检查资料名称。"
                    : "资料名称存在重复，请在应用内设置唯一的资料名称。"
                await postCampusEntryNotification(success: false)
                return .result(dialog: "\(message)")
            }
            profile = matches.first
        }

        guard let profile else {
            await postCampusEntryNotification(success: false)
            return .result(dialog: "请先在应用内保存入校资料并设置默认资料。")
        }

        let outcome = await store.submitEntry(
            profileId: profile.id,
            campusesOverride: campus?.campusLocations,
            source: .shortcut,
            forceRepeat: forceRepeat
        )
        await postCampusEntryNotification(success: outcome.isSuccess)
        return .result(dialog: "\(outcome.message)")
    }
}

struct CheckCampusEntryStatusIntent: AppIntent {
    static var title: LocalizedStringResource = "查询今日入校状态"
    static var description = IntentDescription("查询今日已成功预约的入校记录数量。")
    static var openAppWhenRun: Bool = false

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard AppAuthStore.isPersistedSessionUnlocked() else {
            return .result(dialog: "请先打开应用完成登录。")
        }
        let store = CampusEntryIntentBridge.shared.resolvedStore()
        let count = store.todaySuccessfulRecords().count
        return .result(dialog: "今日已有 \(count) 条成功入校预约记录。")
    }
}

struct CampusWorkbenchShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: BookCampusEntryIntent(),
            phrases: ["使用\(.applicationName)预约入校", "在\(.applicationName)预约今日入校"]
        )
        AppShortcut(
            intent: CheckCampusEntryStatusIntent(),
            phrases: ["使用\(.applicationName)查询入校状态", "在\(.applicationName)查询今日入校预约"]
        )
    }
}

private func postCampusEntryNotification(success: Bool) async {
    let center = UNUserNotificationCenter.current()
    let settings = await center.notificationSettings()
    guard [.authorized, .provisional, .ephemeral].contains(settings.authorizationStatus) else { return }

    let content = UNMutableNotificationContent()
    content.title = "入校预约"
    content.body = success
        ? "入校预约已完成，请在应用内查看结果。"
        : "入校预约未完成，请在应用内查看详情。"
    let request = UNNotificationRequest(
        identifier: "campus-entry-\(UUID().uuidString)",
        content: content,
        trigger: nil
    )
    try? await center.add(request)
}
