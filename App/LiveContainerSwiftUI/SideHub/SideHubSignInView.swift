//
//  SideHubSignInView.swift
//  SideHub
//
//  SideHub's own Apple ID sign-in form and two-factor code prompt.
//

import SwiftUI
import SideHubJIT

/// The sign-in form. Used in Settings and in first-run setup.
struct SideHubSignInForm: View {
    @ObservedObject private var account = SideHubAccount.shared
    @State private var appleID = UserDefaults.standard.string(forKey: "SHAccountAppleID") ?? ""
    @State private var password = ""
    @State private var remember = true
    @FocusState private var focus: Field?
    var onSuccess: (() -> Void)? = nil

    private enum Field { case appleID, password }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(spacing: 0) {
                TextField("Apple ID (email)", text: $appleID)
                    .textContentType(.username)
                    .keyboardType(.emailAddress)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($focus, equals: .appleID)
                    .submitLabel(.next)
                    .onSubmit { focus = .password }
                    .padding(12)
                Divider()
                SecureField("Password", text: $password)
                    .textContentType(.password)
                    .focused($focus, equals: .password)
                    .submitLabel(.go)
                    .onSubmit(signIn)
                    .padding(12)
            }
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(.secondarySystemBackground)))

            Toggle("Remember password for automatic refresh", isOn: $remember)
                .font(.callout)

            Button(action: signIn) {
                HStack {
                    if account.stage.isWorking { ProgressView().tint(.white) }
                    Text(account.stage.isWorking ? "Signing in…" : "Sign In")
                        .fontWeight(.semibold)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .disabled(account.stage.isWorking || appleID.isEmpty || password.isEmpty)

            SideHubStageText(stage: account.stage)

            Text("Your Apple ID and password go only to Apple. The password is saved in this iPhone's keychain so SideHub can refresh itself, and never leaves this iPhone otherwise. Use a free Apple ID; a separate one just for sideloading works well.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .sideHubTwoFactorSheet()
        .onChange(of: account.stage) { _, stage in
            if case .succeeded = stage { password = ""; onSuccess?() }
        }
    }

    private func signIn() {
        focus = nil
        let id = appleID, pw = password, keep = remember
        Task { await account.signIn(appleID: id, password: pw, remember: keep, bundleID: SideHubRefresh.bundleID) }
    }
}

struct SideHubStageText: View {
    let stage: SideHubAccount.Stage

    var body: some View {
        switch stage {
        case .idle:
            EmptyView()
        case .working(let text):
            Label(text, systemImage: "hourglass").font(.callout).foregroundStyle(.secondary)
        case .failed(let text):
            Label(text, systemImage: "exclamationmark.triangle.fill").font(.callout).foregroundStyle(.red)
        case .succeeded(let text):
            Label(text, systemImage: "checkmark.seal.fill").font(.callout).foregroundStyle(.green)
        }
    }
}

/// Settings screen wrapper around the form.
struct SideHubSignInView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Image(systemName: "person.crop.circle.badge.checkmark")
                    .font(.system(size: 48))
                    .foregroundStyle(.tint)
                Text("Sign in with your Apple ID")
                    .font(.title2.bold())
                Text("SideHub uses it to make its own signing certificate and keep itself and your apps signed.")
                    .foregroundStyle(.secondary)
                SideHubSignInForm(onSuccess: { dismiss() })
            }
            .padding(24)
        }
        .navigationTitle("Apple ID")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Two-factor prompt

private struct TwoFactorSheet: ViewModifier {
    @ObservedObject private var account = SideHubAccount.shared

    func body(content: Content) -> some View {
        content.sheet(item: $account.twoFactor) { prompt in
            TwoFactorView(prompt: prompt)
                .interactiveDismissDisabled()
        }
    }
}

extension View {
    func sideHubTwoFactorSheet() -> some View { modifier(TwoFactorSheet()) }
}

private struct TwoFactorView: View {
    let prompt: SideHubAccount.TwoFactorPrompt
    @State private var code = ""
    @FocusState private var focused: Bool

    var body: some View {
        NavigationView {
            VStack(alignment: .leading, spacing: 18) {
                Image(systemName: "lock.shield.fill").font(.system(size: 44)).foregroundStyle(.tint)
                Text("Two-factor code").font(.title2.bold())
                Text(prompt.message).foregroundStyle(.secondary)
                if let error = prompt.error {
                    Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red).font(.callout)
                }
                TextField("000000", text: $code)
                    .keyboardType(.numberPad)
                    .textContentType(.oneTimeCode)
                    .font(.system(size: 34, weight: .semibold, design: .monospaced))
                    .multilineTextAlignment(.center)
                    .padding(12)
                    .background(RoundedRectangle(cornerRadius: 12).fill(Color(.secondarySystemBackground)))
                    .focused($focused)
                    .onChange(of: code) { _, new in
                        let digits = String(new.filter(\.isNumber).prefix(6))
                        if digits != new { code = digits }
                        if digits.count == 6 { SideHubAccount.shared.submitCode(digits) }
                    }
                Button("Verify") { SideHubAccount.shared.submitCode(code) }
                    .buttonStyle(.borderedProminent)
                    .frame(maxWidth: .infinity)
                    .disabled(code.count != 6)
                if !prompt.phones.isEmpty {
                    Menu {
                        ForEach(prompt.phones) { phone in
                            Button("Text \(phone.number)") { SideHubAccount.shared.requestText(to: phone) }
                            Button("Call \(phone.number)") { SideHubAccount.shared.requestCall(to: phone) }
                        }
                    } label: {
                        Label("Didn't get a code?", systemImage: "message")
                    }
                    .frame(maxWidth: .infinity)
                }
                Spacer()
            }
            .padding(24)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { SideHubAccount.shared.cancelTwoFactor() }
                }
            }
            .onAppear { focused = true }
        }
    }
}
