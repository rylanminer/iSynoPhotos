//
//  SynologyLoginView.swift
//  iSynoPhotosMessages
//

import Messages
import SwiftUI

struct SynologyLoginView: View {
    @Bindable var viewModel: SynologyPickerViewModel
    let onRequestPresentationStyle: (MSMessagesAppPresentationStyle) -> Void

    @State private var serverURL = ""
    @State private var username = ""
    @State private var password = ""
    @State private var otpCode = ""
    @FocusState private var focusedField: Field?

    private enum Field: Hashable {
        case serverURL
        case username
        case password
        case otp
    }

    private var canSubmit: Bool {
        !serverURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !password.isEmpty &&
        !viewModel.isAuthenticating
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                header

                VStack(spacing: 10) {
                    TextField("QuickConnect ID or https://nas.local:5001", text: $serverURL)
                        .textContentType(.URL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.next)
                        .focused($focusedField, equals: .serverURL)
                        .onSubmit { focusedField = .username }
                        .padding(10)
                        .background(.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))

                    TextField("Username", text: $username)
                        .textContentType(.username)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.next)
                        .focused($focusedField, equals: .username)
                        .onSubmit { focusedField = .password }
                        .padding(10)
                        .background(.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))

                    SecureField("Password", text: $password)
                        .textContentType(.password)
                        .submitLabel(viewModel.requiresTwoFactorCode ? .next : .go)
                        .focused($focusedField, equals: .password)
                        .onSubmit {
                            if viewModel.requiresTwoFactorCode {
                                focusedField = .otp
                            } else {
                                submit()
                            }
                        }
                        .padding(10)
                        .background(.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))

                    if viewModel.requiresTwoFactorCode {
                        TextField("2FA OTP Code", text: $otpCode)
                            .keyboardType(.numberPad)
                            .textContentType(.oneTimeCode)
                            .focused($focusedField, equals: .otp)
                            .padding(10)
                            .background(.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                    }
                }

                if let errorMessage = viewModel.errorMessage {
                    Text(errorMessage)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }

                Button(action: submit) {
                    HStack {
                        Spacer()
                        if viewModel.isAuthenticating {
                            ProgressView()
                                .tint(.white)
                        } else {
                            Text("Sign In")
                                .fontWeight(.semibold)
                        }
                        Spacer()
                    }
                    .padding(.vertical, 10)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!canSubmit)
            }
            .padding()
        }
        .task {
            let defaults = await viewModel.savedLoginDefaults()
            if serverURL.isEmpty {
                serverURL = defaults.serverURL
            }
            if username.isEmpty {
                username = defaults.username
            }
        }
        .onChange(of: focusedField) { _, newValue in
            if newValue != nil && viewModel.presentationStyle == .compact {
                onRequestPresentationStyle(.expanded)
            }
        }
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("iSynoPhotos")
                    .font(.headline)
                Text("Sign in to your Synology NAS")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if viewModel.presentationStyle == .compact {
                Button {
                    onRequestPresentationStyle(.expanded)
                } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.subheadline)
                }
                .accessibilityLabel("Expand")
            }
        }
    }

    private func submit() {
        guard canSubmit else { return }
        focusedField = nil
        Task {
            await viewModel.signIn(
                serverURL: serverURL,
                username: username,
                password: password,
                otpCode: otpCode
            )
            if viewModel.isAuthenticated {
                password = ""
                otpCode = ""
            }
        }
    }
}
