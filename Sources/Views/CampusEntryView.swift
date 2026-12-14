import SwiftUI
import UIKit

struct CampusEntryView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var campusEntryStore: CampusEntryStore
    @EnvironmentObject private var webVPNStore: WebVPNStore
    @Binding var showVisitorLogin: Bool
    @Binding var showWebVPNLogin: Bool

    @State private var selectedProfileId: String = ""
    @State private var selectedCampuses: Set<CampusLocation> = Set(CampusLocation.allCases)
    @State private var editorItem: ProfileEditorItem?
    @State private var pendingDeleteProfile: CampusEntryProfile?
    @State private var showClearRecordsConfirm = false
    @State private var copiedLink = false

    init(showVisitorLogin: Binding<Bool>, showWebVPNLogin: Binding<Bool>) {
        self._showVisitorLogin = showVisitorLogin
        self._showWebVPNLogin = showWebVPNLogin
    }

    private var selectedProfile: CampusEntryProfile? {
        campusEntryStore.profiles.first(where: { $0.id == selectedProfileId })
            ?? campusEntryStore.defaultProfile
    }

    private var safeProfileIdBinding: Binding<String> {
        Binding(
            get: {
                if campusEntryStore.profiles.contains(where: { $0.id == selectedProfileId }) {
                    return selectedProfileId
                }
                return campusEntryStore.defaultProfile?.id ?? ""
            },
            set: { newId in
                selectedProfileId = newId
                if let profile = campusEntryStore.profiles.first(where: { $0.id == newId }) {
                    selectedCampuses = Set(CampusLocation.normalized(profile.campuses))
                }
            }
        )
    }

    var body: some View {
        NavigationStack {
            List {
                if !campusEntryStore.statusMessage.isEmpty {
                    Section {
                        NoticeBanner(
                            message: campusEntryStore.statusMessage,
                            isError: campusEntryStore.isError
                        )
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                    }
                }

                CampusEntryQuickSubmitSection(
                    profiles: campusEntryStore.profiles,
                    selectedProfileId: safeProfileIdBinding,
                    selectedCampuses: $selectedCampuses,
                    autoDebounceEnabled: $campusEntryStore.autoDebounceEnabled,
                    isSubmitting: campusEntryStore.isSubmitting,
                    isVisitorAuthenticated: webVPNStore.isVisitorAuthenticated,
                    visitorDisplayName: webVPNStore.visitorSession?.displayName,
                    isWebVPNAuthenticated: webVPNStore.isWebVPNAuthenticated,
                    webVPNDisplayName: webVPNStore.webVPNSession?.displayName ?? webVPNStore.webVPNSession?.username,
                    onTapVisitorLogin: { showVisitorLogin = true },
                    onTapWebVPNLogin: { showWebVPNLogin = true },
                    onSubmit: submitSelectedEntry
                )

                CampusEntryProfilesSection(
                    profiles: campusEntryStore.profiles,
                    isSyncing: campusEntryStore.isSyncingProfile,
                    onAdd: {
                        let initial = CampusEntryProfile(
                            campuses: CampusLocation.normalized(Array(selectedCampuses)),
                            isDefault: campusEntryStore.profiles.isEmpty
                        )
                        editorItem = ProfileEditorItem(profile: initial, isNew: true)
                    },
                    onSync: {
                        Task { @MainActor in
                            await campusEntryStore.syncProfileFromServer()
                        }
                    },
                    onEdit: { profile in
                        editorItem = ProfileEditorItem(profile: profile, isNew: false)
                    },
                    onSetDefault: { profile in
                        campusEntryStore.setDefaultProfile(id: profile.id)
                    },
                    onDelete: { profile in
                        pendingDeleteProfile = profile
                    }
                )

                CampusEntryShortcutsGuideSection(
                    copiedLink: copiedLink,
                    onOpenShortcuts: openShortcutsApp,
                    onCopyTriggerURL: copyTriggerURL
                )

                CampusEntryRecordsSection(
                    records: campusEntryStore.records,
                    profiles: campusEntryStore.profiles,
                    onRequestClear: { showClearRecordsConfirm = true }
                )
            }
            .navigationTitle("预约入校")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") {
                        dismiss()
                    }
                }
            }
            .onAppear {
                syncSelection(with: campusEntryStore.profiles, applyDefaultCampus: true)
            }
            .onChange(of: campusEntryStore.profiles) { profiles in
                syncSelection(with: profiles, applyDefaultCampus: false)
            }
            .onChange(of: selectedProfileId) { newId in
                if let profile = campusEntryStore.profiles.first(where: { $0.id == newId }) {
                    selectedCampuses = Set(CampusLocation.normalized(profile.campuses))
                }
            }
            .sheet(item: $editorItem) { item in
                CampusEntryProfileEditorSheet(
                    initialProfile: item.profile,
                    isNew: item.isNew
                ) { updated in
                    campusEntryStore.upsertProfile(updated)
                    selectedProfileId = updated.id
                    selectedCampuses = Set(CampusLocation.normalized(updated.campuses))
                }
            }
            .alert(
                "确认删除该档案？",
                isPresented: Binding(
                    get: { pendingDeleteProfile != nil },
                    set: { isPresented in
                        if !isPresented {
                            pendingDeleteProfile = nil
                        }
                    }
                ),
                presenting: pendingDeleteProfile
            ) { profile in
                Button("删除", role: .destructive) {
                    campusEntryStore.deleteProfile(id: profile.id)
                    pendingDeleteProfile = nil
                }
                Button("取消", role: .cancel) {
                    pendingDeleteProfile = nil
                }
            } message: { profile in
                Text("删除「\(profile.displayTitle)」后将从本机钥匙串移除，需重新填写或同步。")
            }
            .confirmationDialog(
                "清空所有入校记录？",
                isPresented: $showClearRecordsConfirm,
                titleVisibility: .visible
            ) {
                Button("清空记录", role: .destructive) {
                    campusEntryStore.clearRecords()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("清空后仅移除本机展示记录，不影响官方已提交申请。")
            }
        }
    }

    private func syncSelection(with profiles: [CampusEntryProfile], applyDefaultCampus: Bool) {
        if let current = profiles.first(where: { $0.id == selectedProfileId }) {
            if applyDefaultCampus {
                selectedCampuses = Set(CampusLocation.normalized(current.campuses))
            }
            return
        }
        if let fallback = profiles.first(where: { $0.isDefault }) ?? profiles.first {
            selectedProfileId = fallback.id
            selectedCampuses = Set(CampusLocation.normalized(fallback.campuses))
        } else {
            selectedProfileId = ""
        }
    }

    private func submitSelectedEntry() {
        guard let profile = selectedProfile else { return }
        let orderedCampuses = CampusLocation.normalized(Array(selectedCampuses))
        Task { @MainActor in
            _ = await campusEntryStore.submitEntry(
                profileId: profile.id,
                campusesOverride: orderedCampuses,
                source: .app
            )
        }
    }

    private func openShortcutsApp() {
        if let url = URL(string: "shortcuts://") {
            UIApplication.shared.open(url)
        }
    }

    private func copyTriggerURL() {
        let ordered = CampusLocation.normalized(Array(selectedCampuses))
        let param = ordered.count == CampusLocation.allCases.count
            ? "全部"
            : ordered.map(\.title).joined(separator: ",")
        var components = URLComponents()
        components.scheme = "shuttleseat"
        components.host = "campus-entry"
        components.path = "/book"
        components.queryItems = [URLQueryItem(name: "campus", value: param)]
        UIPasteboard.general.string = components.string ?? "shuttleseat://campus-entry/book"
        copiedLink = true
        campusEntryStore.setNotice("已复制 URL 触发链接（\(CampusLocation.formattedSummary(ordered))）")
    }
}

private struct ProfileEditorItem: Identifiable {
    let id = UUID().uuidString
    let profile: CampusEntryProfile
    let isNew: Bool
}

private enum CampusEntryMask {
    static func idCard(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "未填证件号" }
        let chars = Array(trimmed)
        if chars.count > 8 {
            let prefix = String(chars.prefix(4))
            let suffix = String(chars.suffix(4))
            let mask = String(repeating: "*", count: chars.count - 8)
            return "\(prefix)\(mask)\(suffix)"
        }
        if chars.count > 4 {
            let prefix = String(chars.prefix(2))
            let suffix = String(chars.suffix(2))
            let mask = String(repeating: "*", count: chars.count - 4)
            return "\(prefix)\(mask)\(suffix)"
        }
        return String(repeating: "*", count: chars.count)
    }
}

private extension CampusEntryProfile {
    var displayTitle: String {
        let trimmedLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedLabel.isEmpty {
            return trimmedLabel
        }
        return trimmedName.isEmpty ? "未命名档案" : trimmedName
    }

    var pickerTitle: String {
        let trimmedLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedLabel.isEmpty && !trimmedName.isEmpty && trimmedLabel != trimmedName {
            return "\(trimmedLabel) · \(trimmedName)"
        }
        return displayTitle
    }
}

private struct CampusEntryQuickSubmitSection: View {
    let profiles: [CampusEntryProfile]
    @Binding var selectedProfileId: String
    @Binding var selectedCampuses: Set<CampusLocation>
    @Binding var autoDebounceEnabled: Bool
    let isSubmitting: Bool
    let isVisitorAuthenticated: Bool
    let visitorDisplayName: String?
    let isWebVPNAuthenticated: Bool
    let webVPNDisplayName: String?
    let onTapVisitorLogin: () -> Void
    let onTapWebVPNLogin: () -> Void
    let onSubmit: () -> Void

    private var hasSelectedProfile: Bool {
        profiles.contains(where: { $0.id == selectedProfileId }) || !profiles.isEmpty
    }

    var body: some View {
        Section("快速提交") {
            HStack(spacing: 8) {
                CampusEntryAuthChip(
                    title: "校内 WebVPN",
                    statusText: isWebVPNAuthenticated ? (nonEmpty(webVPNDisplayName) ?? "已就绪") : "去登录",
                    isAuthenticated: isWebVPNAuthenticated,
                    action: onTapWebVPNLogin
                )
                CampusEntryAuthChip(
                    title: "访客备用会话",
                    statusText: isVisitorAuthenticated ? (nonEmpty(visitorDisplayName) ?? "已登录") : "可选",
                    isAuthenticated: isVisitorAuthenticated,
                    action: onTapVisitorLogin
                )
            }
            .listRowInsets(EdgeInsets(top: 8, leading: 14, bottom: 8, trailing: 14))

            if profiles.isEmpty {
                EmptyStateRow(
                    icon: "person.text.rectangle",
                    title: "暂无入校档案",
                    subtitle: "请先在下方新增档案或从已登录账号同步"
                )
            } else {
                Picker("入校档案", selection: $selectedProfileId) {
                    ForEach(profiles) { profile in
                        Text(profile.pickerTitle).tag(profile.id)
                    }
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("目标校区（可多选，已选 \(selectedCampuses.count) 个）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button(selectedCampuses.count == CampusLocation.allCases.count ? "仅和平街" : "全选三校区") {
                        if selectedCampuses.count == CampusLocation.allCases.count {
                            selectedCampuses = [.hepingjie]
                        } else {
                            selectedCampuses = Set(CampusLocation.allCases)
                        }
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(AppTheme.accent)
                    .buttonStyle(.borderless)
                }
                HStack(spacing: 8) {
                    ForEach(CampusLocation.allCases) { campus in
                        let isSelected = selectedCampuses.contains(campus)
                        Button {
                            if isSelected {
                                if selectedCampuses.count > 1 {
                                    selectedCampuses.remove(campus)
                                }
                            } else {
                                selectedCampuses.insert(campus)
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                    .font(.caption)
                                Text(campus.title)
                                    .font(.subheadline.weight(.semibold))
                            }
                            .foregroundStyle(isSelected ? Color.white : Color.primary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(
                                isSelected ? AppTheme.accent : Color.secondary.opacity(0.14),
                                in: RoundedRectangle(cornerRadius: AppTheme.controlRadius, style: .continuous)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(.vertical, 4)

            Button(action: onSubmit) {
                PrimaryActionButtonLabel(
                    title: isSubmitting ? "正在提交…" : "立即预约入校",
                    icon: "checkmark.seal.fill",
                    isLoading: isSubmitting
                )
            }
            .buttonStyle(.borderedProminent)
            .tint(AppTheme.accent)
            .disabled(isSubmitting || !hasSelectedProfile)

            Toggle("同日同校区防重复提交", isOn: $autoDebounceEnabled)
                .tint(AppTheme.accent)
        }
    }

    private func nonEmpty(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}

private struct CampusEntryAuthChip: View {
    let title: String
    let statusText: String
    let isAuthenticated: Bool
    let action: () -> Void

    var body: some View {
        let tone: StatusTone = isAuthenticated ? .success : .warning
        Button(action: action) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 5) {
                    Image(systemName: isAuthenticated ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(tone.color)
                    Text(title)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }
                Text(statusText)
                    .font(.caption2)
                    .foregroundStyle(isAuthenticated ? Color.secondary : AppTheme.accent)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(
                tone.color.opacity(0.10),
                in: RoundedRectangle(cornerRadius: AppTheme.controlRadius, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: AppTheme.controlRadius, style: .continuous)
                    .stroke(tone.color.opacity(0.28), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }
}

private struct CampusEntryProfilesSection: View {
    let profiles: [CampusEntryProfile]
    let isSyncing: Bool
    let onAdd: () -> Void
    let onSync: () -> Void
    let onEdit: (CampusEntryProfile) -> Void
    let onSetDefault: (CampusEntryProfile) -> Void
    let onDelete: (CampusEntryProfile) -> Void

    var body: some View {
        Section("入校资料档案（钥匙串加密保存）") {
            if profiles.isEmpty {
                EmptyStateRow(
                    icon: "lock.doc",
                    title: "尚未保存入校资料",
                    subtitle: "支持保存本人或家属档案，敏感信息仅加密存于本机"
                )
            } else {
                ForEach(profiles) { profile in
                    CampusEntryProfileRow(
                        profile: profile,
                        onEdit: { onEdit(profile) },
                        onSetDefault: { onSetDefault(profile) },
                        onDelete: { onDelete(profile) }
                    )
                }
            }

            Button(action: onAdd) {
                HStack {
                    Text("+ 新增档案")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(AppTheme.accent)
                    Spacer()
                    Image(systemName: "person.badge.plus")
                        .foregroundStyle(AppTheme.accent)
                }
            }

            Button(action: onSync) {
                HStack {
                    Text(isSyncing ? "正在同步…" : "从已登录账号同步")
                        .font(.subheadline)
                    Spacer()
                    if isSyncing {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .foregroundStyle(AppTheme.accent)
                    }
                }
            }
            .disabled(isSyncing)
        }
    }
}

private struct CampusEntryProfileRow: View {
    let profile: CampusEntryProfile
    let onEdit: () -> Void
    let onSetDefault: () -> Void
    let onDelete: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(profile.displayTitle)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    if profile.isDefault {
                        StatusBadge(text: "默认", tone: .accent)
                    }
                    StatusBadge(text: CampusLocation.formattedSummary(profile.campuses), tone: .neutral)
                }
                Text("\(profile.name.isEmpty ? "未填姓名" : profile.name) · \(CampusEntryMask.idCard(profile.idCard))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

            Menu {
                Button("编辑档案", action: onEdit)
                if !profile.isDefault {
                    Button("设为默认", action: onSetDefault)
                }
                Button("删除档案", role: .destructive, action: onDelete)
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.title3)
                    .foregroundStyle(AppTheme.accent)
                    .padding(.vertical, 4)
            }
            .buttonStyle(.borderless)
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .onTapGesture(perform: onEdit)
        .swipeActions(edge: .leading, allowsFullSwipe: false) {
            if !profile.isDefault {
                Button("设为默认", action: onSetDefault)
                    .tint(AppTheme.accent)
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button("删除", role: .destructive, action: onDelete)
            Button("编辑", action: onEdit)
                .tint(AppTheme.accent)
        }
    }
}

private struct CampusEntryShortcutsGuideSection: View {
    let copiedLink: Bool
    let onOpenShortcuts: () -> Void
    let onCopyTriggerURL: () -> Void

    private let steps: [String] = [
        "打开系统「快捷指令」→ 底部「自动化」→「+ 个人自动化」→「到达」",
        "位置选择「北京中医药大学和平街校区 / 良乡校区」，勾选「立即运行」",
        "添加操作搜索「北中医工作台」→ 选择「预约今日入校」（可指定校区）"
    ]

    var body: some View {
        Section("苹果快捷指令（靠近学校自动预约）") {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(Array(steps.enumerated()), id: \.offset) { index, text in
                    HStack(alignment: .top, spacing: 10) {
                        Text("\(index + 1)")
                            .font(.caption2.weight(.bold).monospacedDigit())
                            .foregroundStyle(AppTheme.accent)
                            .frame(width: 20, height: 20)
                            .background(
                                AppTheme.accent.opacity(0.16),
                                in: RoundedRectangle(cornerRadius: AppTheme.badgeRadius, style: .continuous)
                            )
                        Text(text)
                            .font(.footnote)
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(.vertical, 4)

            Button(action: onOpenShortcuts) {
                HStack {
                    Label("打开快捷指令 App", systemImage: "arrow.up.forward.app")
                        .foregroundStyle(AppTheme.accent)
                    Spacer()
                }
            }

            Button(action: onCopyTriggerURL) {
                HStack {
                    Label(
                        copiedLink ? "已复制 URL 触发链接" : "复制 URL 触发链接",
                        systemImage: copiedLink ? "checkmark.circle.fill" : "doc.on.doc"
                    )
                    .foregroundStyle(copiedLink ? AppTheme.success : AppTheme.accent)
                    Spacer()
                }
            }
        }
    }
}

private struct CampusEntryRecordsSection: View {
    let records: [CampusEntryRecord]
    let profiles: [CampusEntryProfile]
    let onRequestClear: () -> Void

    var body: some View {
        Section(records.isEmpty ? "入校预约记录" : "入校预约记录（\(records.count)）") {
            if records.isEmpty {
                EmptyStateRow(
                    icon: "clock.arrow.circlepath",
                    title: "暂无入校记录",
                    subtitle: "提交申请后将在此显示状态与单号"
                )
            } else {
                ForEach(records) { record in
                    CampusEntryRecordRow(
                        record: record,
                        profileTitle: profileTitle(for: record.profileId)
                    )
                }

                Button("清空记录", role: .destructive, action: onRequestClear)
            }
        }
    }

    private func profileTitle(for profileId: String) -> String? {
        profiles.first(where: { $0.id == profileId })?.displayTitle
    }
}

private struct CampusEntryRecordRow: View {
    let record: CampusEntryRecord
    let profileTitle: String?

    private var routeText: String {
        record.route == .direct ? "直连" : "WebVPN"
    }

    private var sourceText: String {
        switch record.source {
        case .app: return "手动"
        case .shortcut: return "快捷指令"
        case .deepLink: return "链接"
        }
    }

    private var statusText: String {
        record.status == .submitted ? "已提交" : "待核实"
    }

    private var statusTone: StatusTone {
        record.status == .submitted ? .success : .warning
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(CampusLocation.formattedSummary(record.campuses))
                    .font(.subheadline.weight(.semibold))
                if let profileTitle {
                    Text("· \(profileTitle)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                StatusBadge(text: statusText, tone: statusTone)
            }

            HStack(spacing: 6) {
                Text(record.day)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                StatusBadge(text: routeText, tone: record.route == .direct ? .accent : .neutral)
                StatusBadge(text: sourceText, tone: .neutral)
            }

            HStack(spacing: 6) {
                Text("提交 \(BeijingTime.formatDateTime(record.submittedAt))")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                if let sessionId = record.sessionId, !sessionId.isEmpty {
                    Text("· 单号 \(sessionId)")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .padding(.vertical, 2)
    }
}

private struct CampusEntryProfileEditorSheet: View {
    @Environment(\.dismiss) private var dismiss

    let isNew: Bool
    let onSave: (CampusEntryProfile) -> Void

    @State private var draft: CampusEntryProfile
    @FocusState private var focusedField: Field?

    private enum Field: Hashable {
        case label
        case name
        case idCard
        case mobile
        case licensePlate
        case reason
    }

    private let baseIDCardTypes = ["身份证", "护照", "港澳居民来往内地通行证", "台湾居民来往大陆通行证"]

    init(initialProfile: CampusEntryProfile, isNew: Bool, onSave: @escaping (CampusEntryProfile) -> Void) {
        var profile = initialProfile
        if profile.genderValue != "1" && profile.genderValue != "2" {
            profile.genderValue = "1"
        }
        if profile.idCardType.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            profile.idCardType = "身份证"
        }
        self._draft = State(initialValue: profile)
        self.isNew = isNew
        self.onSave = onSave
    }

    private var idCardTypes: [String] {
        let current = draft.idCardType.trimmingCharacters(in: .whitespacesAndNewlines)
        if !current.isEmpty && !baseIDCardTypes.contains(current) {
            return [current] + baseIDCardTypes
        }
        return baseIDCardTypes
    }

    private var canSave: Bool {
        !draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("基本信息") {
                    TextField("档案备注（如：本人、家属）", text: $draft.label)
                        .focused($focusedField, equals: .label)
                    TextField("姓名（必填）", text: $draft.name)
                        .focused($focusedField, equals: .name)
                    Picker("性别", selection: $draft.genderValue) {
                        Text("男").tag("1")
                        Text("女").tag("2")
                    }
                    Picker("证件类型", selection: $draft.idCardType) {
                        ForEach(idCardTypes, id: \.self) { type in
                            Text(type).tag(type)
                        }
                    }
                    TextField("证件号码", text: $draft.idCard)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                        .focused($focusedField, equals: .idCard)
                    TextField("手机号", text: $draft.mobile)
                        .keyboardType(.phonePad)
                        .focused($focusedField, equals: .mobile)
                }

                Section("入校偏好") {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("默认校区（可多选）")
                                .font(.subheadline)
                            Spacer()
                            Button(draft.campuses.count == CampusLocation.allCases.count ? "仅和平街" : "全选三校区") {
                                if draft.campuses.count == CampusLocation.allCases.count {
                                    draft.campuses = [.hepingjie]
                                } else {
                                    draft.campuses = CampusLocation.allCases
                                }
                            }
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(AppTheme.accent)
                            .buttonStyle(.borderless)
                        }
                        HStack(spacing: 8) {
                            ForEach(CampusLocation.allCases) { campus in
                                let isSelected = draft.campuses.contains(campus)
                                Button {
                                    var set = Set(draft.campuses)
                                    if isSelected {
                                        if set.count > 1 { set.remove(campus) }
                                    } else {
                                        set.insert(campus)
                                    }
                                    draft.campuses = CampusLocation.normalized(Array(set))
                                } label: {
                                    HStack(spacing: 4) {
                                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                            .font(.caption)
                                        Text(campus.title)
                                            .font(.subheadline.weight(.semibold))
                                    }
                                    .foregroundStyle(isSelected ? Color.white : Color.primary)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 8)
                                    .background(
                                        isSelected ? AppTheme.accent : Color.secondary.opacity(0.14),
                                        in: RoundedRectangle(cornerRadius: AppTheme.controlRadius, style: .continuous)
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .padding(.vertical, 2)
                    TextField("车牌号（选填）", text: $draft.licensePlate)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                        .focused($focusedField, equals: .licensePlate)
                    TextField("入校事由", text: $draft.reason)
                        .focused($focusedField, equals: .reason)
                    Toggle("设为默认档案", isOn: $draft.isDefault)
                        .tint(AppTheme.accent)
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle(isNew ? "新增入校档案" : "编辑入校档案")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        focusedField = nil
                        onSave(draft)
                        dismiss()
                    }
                    .disabled(!canSave)
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("完成") {
                        focusedField = nil
                    }
                }
            }
        }
    }
}
