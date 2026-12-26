import SwiftUI

struct AppLockView: View {
    @EnvironmentObject private var authStore: AppAuthStore

    @State private var username = ""
    @State private var password = ""
    @FocusState private var focusedField: Field?

    private enum Field {
        case username
        case password
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 24) {
                Spacer(minLength: 24)

                VStack(spacing: 10) {
                    Image(systemName: "lock.shield.fill")
                        .font(.system(size: 46))
                        .foregroundStyle(AppTheme.accent)
                    Text("北中医工作台")
                        .font(.title2.weight(.bold))
                }

                VStack(spacing: 12) {
                    TextField("账号", text: $username)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.next)
                        .focused($focusedField, equals: .username)
                        .onSubmit { focusedField = .password }
                        .padding(12)
                        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: AppTheme.controlRadius, style: .continuous))

                    SecureField("密码", text: $password)
                        .submitLabel(.go)
                        .focused($focusedField, equals: .password)
                        .onSubmit { submit() }
                        .padding(12)
                        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: AppTheme.controlRadius, style: .continuous))
                }

                if !authStore.errorMessage.isEmpty {
                    NoticeBanner(message: authStore.errorMessage, isError: true)
                }

                Button(action: submit) {
                    PrimaryActionButtonLabel(title: "登录", icon: "arrow.right.circle.fill", isLoading: authStore.isBusy)
                }
                .buttonStyle(.borderedProminent)
                .tint(AppTheme.accent)
                .disabled(authStore.isBusy || username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || password.isEmpty)

                Spacer()
            }
            .padding(.horizontal, 24)
            .background(Color(.systemBackground))
        }
    }

    private func submit() {
        focusedField = nil
        let u = username
        let p = password
        password = ""
        Task { @MainActor in
            await authStore.login(username: u, password: p)
        }
    }
}
