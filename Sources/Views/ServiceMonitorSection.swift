import SwiftUI

struct ServiceMonitorSection: View {
    @EnvironmentObject private var store: BookingStore

    private var overallBadge: (text: String, tone: StatusTone) {
        if store.isCheckingServices {
            return ("检测中", .accent)
        }
        if case .failed = store.serviceHealth.official {
            return ("接口异常", .danger)
        }
        if case .failed = store.serviceHealth.relay {
            return ("中转异常", .danger)
        }
        if case .idle = store.serviceHealth.official {
            return ("待检测", .neutral)
        }
        if case .warning = store.serviceHealth.official {
            return ("待登录", .warning)
        }
        return ("运行正常", .success)
    }

    private var keepAliveBadge: (text: String, tone: StatusTone) {
        if store.isBackgroundKeepAliveRunning {
            return ("运行中", .success)
        }
        if store.isKeepingAwake {
            return ("前台常亮", .warning)
        }
        if store.backgroundKeepAliveEnabled {
            return ("待机就绪", .neutral)
        }
        return ("已关闭", .warning)
    }

    private var schedulerBadge: (text: String, tone: StatusTone) {
        let count = store.activePlanCount
        if count > 0 {
            return ("监控中 · \(count) 个", .success)
        }
        return ("待机", .neutral)
    }

    var body: some View {
        Section {
            HStack(spacing: 10) {
                Label("服务监控", systemImage: "waveform.path.ecg")
                    .font(.subheadline.weight(.semibold))
                StatusBadge(text: overallBadge.text, tone: overallBadge.tone)
                Spacer(minLength: 0)
                Button {
                    Task { @MainActor in await store.runServiceHealthCheck() }
                } label: {
                    if store.isCheckingServices {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Text("检测")
                            .font(.caption.weight(.semibold))
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .tint(AppTheme.accent)
                .disabled(store.isCheckingServices)
            }

            probeRow(title: "官方接口", icon: "network", state: store.serviceHealth.official)
            probeRow(title: "支付中转", icon: "arrow.triangle.2.circlepath", state: store.serviceHealth.relay)

            HStack(spacing: 8) {
                Image(systemName: "bolt.shield")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(width: 18)
                Text("后台保活")
                    .font(.footnote)
                Spacer(minLength: 8)
                StatusBadge(text: keepAliveBadge.text, tone: keepAliveBadge.tone)
            }

            HStack(spacing: 8) {
                Image(systemName: "clock.badge.checkmark")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(width: 18)
                Text("定时调度")
                    .font(.footnote)
                Spacer(minLength: 8)
                StatusBadge(text: schedulerBadge.text, tone: schedulerBadge.tone)
            }
        } footer: {
            if let checkedAt = store.serviceHealth.checkedAt {
                Text("上次检测：\(BeijingTime.formatDateTime(checkedAt))")
            }
        }
        .onAppear {
            if store.serviceHealth.checkedAt == nil && !store.isCheckingServices {
                Task { @MainActor in await store.runServiceHealthCheck() }
            }
        }
    }

    @ViewBuilder
    private func probeRow(title: String, icon: String, state: ServiceHealthSnapshot.ProbeState) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(width: 18)
                Text(title)
                    .font(.footnote)
                Spacer(minLength: 8)
                switch state {
                case .idle:
                    StatusBadge(text: "待检测", tone: .neutral)
                case .checking:
                    StatusBadge(text: "检测中", tone: .accent)
                case .healthy(let detail):
                    StatusBadge(text: detail, tone: .success)
                case .warning(let detail):
                    StatusBadge(text: detail, tone: .warning)
                case .failed:
                    StatusBadge(text: "异常", tone: .danger)
                }
            }
            if case .failed(let message) = state {
                Text(message)
                    .font(.caption2)
                    .foregroundStyle(AppTheme.danger)
                    .padding(.leading, 26)
            }
        }
    }
}
