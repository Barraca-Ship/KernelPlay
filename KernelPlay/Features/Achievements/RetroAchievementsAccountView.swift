import SwiftUI

/// Link / unlink a RetroAchievements account. Used from Ajustes and from the Logros tab.
public struct RetroAchievementsAccountView: View {
    @Environment(RetroAchievementsAccount.self) private var account

    @State private var username = ""
    @State private var password = ""
    @FocusState private var focusedField: Field?

    private enum Field {
        case username
        case password
    }

    public init() {}

    public var body: some View {
        @Bindable var account = account

        List {
            if let profile = account.profile {
                Section {
                    HStack(spacing: 14) {
                        avatar(profile.avatarURL)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(profile.username)
                                .font(.system(size: 18, weight: .bold))
                            Text("\(profile.hardcoreScore) puntos hardcore · \(profile.softcoreScore) softcore")
                                .font(.system(size: 13))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                } header: {
                    Text("Cuenta vinculada")
                }

                Section {
                    Toggle("Modo hardcore", isOn: $account.hardcoreEnabled)
                } footer: {
                    Text("En hardcore se desactivan estados guardados, cámara lenta y trucos. Los logros valen el doble en RetroAchievements.")
                }

                Section {
                    Button("Actualizar perfil") {
                        Task { await account.refresh() }
                    }
                    .disabled(account.isWorking)

                    Button("Cerrar sesión", role: .destructive) {
                        account.logout()
                    }
                }
            } else {
                Section {
                    TextField("Usuario", text: $username)
                        .textContentType(.username)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($focusedField, equals: .username)
                        .submitLabel(.next)
                        .onSubmit { focusedField = .password }

                    SecureField("Contraseña", text: $password)
                        .textContentType(.password)
                        .focused($focusedField, equals: .password)
                        .submitLabel(.go)
                        .onSubmit(signIn)
                } header: {
                    Text("Inicia sesión en RetroAchievements")
                } footer: {
                    Text("La contraseña solo se envía a retroachievements.org para obtener un token de sesión. KernelPlay guarda únicamente ese token, en el Llavero del iPhone.")
                }

                Section {
                    Button(action: signIn) {
                        HStack {
                            Text("Iniciar sesión")
                            Spacer()
                            if account.isWorking {
                                ProgressView()
                            }
                        }
                    }
                    .disabled(account.isWorking || username.isEmpty || password.isEmpty)

                    Link("Crear una cuenta gratuita", destination: URL(string: "https://retroachievements.org/createaccount.php")!)
                }
            }

            if let error = account.lastError {
                Section {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(KernelTheme.warningAmber)
                }
            }

            Section {
                Text("Consolas compatibles: PS1, PSP, N64, SNES, GBA, NDS, GameCube y Wii. Switch y 3DS no tienen logros en RetroAchievements y usan los hitos de KernelPlay.")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("RetroAchievements")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func signIn() {
        guard !account.isWorking else { return }
        let user = username
        let pass = password
        Task {
            await account.login(username: user, password: pass)
            if account.isLoggedIn {
                password = ""
            }
        }
    }

    @ViewBuilder
    private func avatar(_ url: URL?) -> some View {
        if let url {
            KernelArtworkImage(url: url, cornerRadius: 28, contentMode: .fill)
                .frame(width: 56, height: 56)
        } else {
            Image(systemName: "person.crop.circle.fill")
                .font(.system(size: 50))
                .foregroundStyle(.secondary)
        }
    }
}
