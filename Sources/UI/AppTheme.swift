import SwiftUI

enum AppTab: Hashable {
    case workbench
    case booking
    case library
    case plansAndOrders
    case settings
}

struct PaymentSheetPayload: Identifiable {
    let id: String
    let order: OrderRecord
    let handoff: PaymentHandoffData
}

enum StatusTone {
    case neutral
    case accent
    case success
    case warning
    case danger

    var color: Color {
        switch self {
        case .neutral: return .secondary
        case .accent: return AppTheme.accent
        case .success: return AppTheme.success
        case .warning: return AppTheme.warning
        case .danger: return AppTheme.danger
        }
    }
}

enum AppTheme {
    static let accent = Color(red: 0.25, green: 0.62, blue: 1.0)
    static let wechatGreen = Color(red: 0.03, green: 0.76, blue: 0.38)
    static let success = Color(red: 0.20, green: 0.78, blue: 0.45)
    static let warning = Color.orange
    static let danger = Color.red

    static let slotA = Color(red: 0.16, green: 0.78, blue: 0.48)
    static let slotB = Color(red: 0.28, green: 0.58, blue: 1.0)

    static let cardRadius: CGFloat = 12
    static let controlRadius: CGFloat = 10
    static let badgeRadius: CGFloat = 6

    static func slotColor(_ slot: AccountSlot) -> Color {
        slot == .A ? slotA : slotB
    }

    static func planTone(_ status: PlanStatus) -> StatusTone {
        switch status {
        case .scheduled: return .accent
        case .running: return .warning
        case .completed: return .success
        case .failed: return .danger
        case .cancelled: return .neutral
        }
    }

    static func taskTone(_ status: TaskStatus) -> StatusTone {
        switch status {
        case .running: return .accent
        case .paymentPending: return .success
        case .partialPaymentPending: return .warning
        case .failed: return .danger
        case .cancelled: return .neutral
        case .resultUnknown: return .warning
        }
    }

    static func orderTone(_ status: OrderStatus) -> StatusTone {
        switch status {
        case .preparing, .submitting: return .accent
        case .success: return .success
        case .failed: return .danger
        case .cancelled: return .neutral
        case .unknown: return .warning
        }
    }

    static func libraryTone(_ status: LibraryPlanStatus) -> StatusTone {
        switch status {
        case .scheduled: return .accent
        case .prewarming, .running: return .warning
        case .completed: return .success
        case .failed: return .danger
        case .cancelled: return .neutral
        }
    }

    static func libraryStatusLabel(_ status: LibraryPlanStatus) -> String {
        switch status {
        case .scheduled: return "待执行"
        case .prewarming: return "预热中"
        case .running: return "执行中"
        case .completed: return "已完成"
        case .failed: return "失败"
        case .cancelled: return "已取消"
        }
    }

    static func probeBadge(_ state: ServiceHealthSnapshot.ProbeState) -> (String, StatusTone) {
        switch state {
        case .idle:
            return ("待检测", .neutral)
        case .checking:
            return ("检测中", .accent)
        case .healthy(let detail):
            return (detail, .success)
        case .warning(let detail):
            return (detail, .warning)
        case .failed:
            return ("异常", .danger)
        }
    }
}

struct StatusBadge: View {
    let text: String
    let tone: StatusTone

    var body: some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(tone.color)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(tone.color.opacity(0.16), in: RoundedRectangle(cornerRadius: AppTheme.badgeRadius, style: .continuous))
    }
}

struct SlotAvatar: View {
    let slot: AccountSlot
    var active: Bool = true

    var body: some View {
        let color = active ? AppTheme.slotColor(slot) : Color.secondary
        Text(slot.rawValue)
            .font(.subheadline.weight(.bold))
            .foregroundStyle(color)
            .frame(width: 28, height: 28)
            .background(color.opacity(0.16), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .stroke(color.opacity(0.45), lineWidth: 1)
            )
    }
}

struct KeepAliveBanner: View {
    let isBackgroundRunning: Bool

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: isBackgroundRunning ? "waveform.circle.fill" : "sun.max.fill")
                .font(.title3)
                .foregroundStyle(isBackgroundRunning ? AppTheme.success : AppTheme.warning)
            VStack(alignment: .leading, spacing: 2) {
                Text(isBackgroundRunning ? "后台保活中" : "前台防锁屏中")
                    .font(.subheadline.weight(.semibold))
                Text(isBackgroundRunning ? "锁屏或切换应用后仍会准点提交" : "请保持界面常亮直至预约开放")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 2)
    }
}

struct NoticeBanner: View {
    let message: String
    let isError: Bool
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil

    var body: some View {
        let tone: StatusTone = isError ? .danger : .success
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: isError ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                .foregroundStyle(tone.color)
            Text(message)
                .font(.footnote)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(AppTheme.accent)
                    .buttonStyle(.borderless)
            }
        }
        .padding(10)
        .background(tone.color.opacity(0.12), in: RoundedRectangle(cornerRadius: AppTheme.controlRadius, style: .continuous))
    }
}

struct EmptyStateRow: View {
    let icon: String
    let title: String
    let subtitle: String

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.title3)
                .foregroundStyle(.secondary)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.medium))
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 6)
    }
}

struct PrimaryActionButtonLabel: View {
    let title: String
    var icon: String? = nil
    var isLoading: Bool = false

    var body: some View {
        HStack(spacing: 8) {
            if isLoading {
                ProgressView().tint(.white)
            } else if let icon {
                Image(systemName: icon)
            }
            Text(title)
                .font(.subheadline.weight(.semibold))
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 4)
    }
}
