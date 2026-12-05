import SwiftUI

/// A third-party component shipped inside KernelPlay.
///
/// Keep `revision` in sync with the pin used by the build scripts and CI workflows whenever a
/// core or library is updated: the source link must point at the exact code in the build.
struct ThirdPartyComponent: Identifiable {
    let name: String
    /// What it does in KernelPlay, in the user's words.
    let usedFor: String
    let license: String
    /// GitHub "owner/name".
    let repository: String
    /// Tag or full commit SHA the build uses.
    let revision: String
    /// Copyright or usage note required or worth showing.
    var notice: String?
    /// Names (without `.txt`) of the license texts bundled from `Resources/Licenses/`.
    var licenseFiles: [String] = []

    var id: String { name }

    var sourceURL: URL? {
        URL(string: "https://github.com/\(repository)/tree/\(revision)")
    }

    var revisionLabel: String {
        let isCommit = revision.count == 40 && revision.allSatisfy(\.isHexDigit)
        return isCommit ? String(revision.prefix(7)) : revision
    }

    static let all: [ThirdPartyComponent] = [
        ThirdPartyComponent(
            name: "MeloVertex",
            usedFor: "Nintendo Switch (basado en Ryujinx)",
            license: "AGPL-3.0-or-later",
            repository: "VertexSelection/MeloVertex",
            revision: "fcd0dc995d3c7e104bcd8a2a0f779d91227be324",
            licenseFiles: ["License-MeloVertex", "License-MeloVertex-ThirdParty", "License-AGPL-3.0"]
        ),
        ThirdPartyComponent(
            name: "Dolphin",
            usedFor: "GameCube y Wii",
            license: "GPL-2.0-or-later",
            repository: "OatmealDome/dolphin-ios",
            revision: "7cac54161659421ed95c2cd1c0b0746539a4cd38",
            licenseFiles: ["License-GPL-2.0"]
        ),
        ThirdPartyComponent(
            name: "Azahar",
            usedFor: "Nintendo 3DS",
            license: "GPL-3.0",
            repository: "azahar-emu/azahar",
            revision: "2127.1",
            licenseFiles: ["License-GPL-3.0"]
        ),
        ThirdPartyComponent(
            name: "PPSSPP",
            usedFor: "PSP",
            license: "GPL-2.0-or-later",
            repository: "hrydgard/ppsspp",
            revision: "v1.20.4",
            licenseFiles: ["License-GPL-2.0"]
        ),
        ThirdPartyComponent(
            name: "melonDS DS",
            usedFor: "Nintendo DS",
            license: "GPL-3.0",
            repository: "JesseTG/melonds-ds",
            revision: "f394adbacb5722ee97c1b37c8064da9a25818310",
            licenseFiles: ["License-GPL-3.0"]
        ),
        ThirdPartyComponent(
            name: "PCSX-ReARMed",
            usedFor: "PlayStation",
            license: "GPL-2.0",
            repository: "libretro/pcsx_rearmed",
            revision: "921faa093e588c892d702b96419af2196f3d08dc",
            licenseFiles: ["License-GPL-2.0"]
        ),
        ThirdPartyComponent(
            name: "SwanStation",
            usedFor: "PlayStation",
            license: "GPL-3.0",
            repository: "libretro/swanstation",
            revision: "631f0fb31b809e0f889d7c551fe695788e39c1d3",
            licenseFiles: ["License-GPL-3.0"]
        ),
        ThirdPartyComponent(
            name: "Mupen64Plus-Next",
            usedFor: "Nintendo 64",
            license: "GPL-2.0",
            repository: "libretro/mupen64plus-libretro-nx",
            revision: "8623e490a8773fcb6c10f424cebbdb0ac44e88ea",
            licenseFiles: ["License-GPL-2.0"]
        ),
        ThirdPartyComponent(
            name: "mGBA",
            usedFor: "Game Boy Advance",
            license: "MPL-2.0",
            repository: "libretro/mgba",
            revision: "1cf9aba08f86ce07e855cb255bfc254c56e24cd8",
            licenseFiles: ["License-MPL-2.0"]
        ),
        ThirdPartyComponent(
            name: "Snes9x",
            usedFor: "Super Nintendo",
            license: "Licencia de Snes9x (uso no comercial)",
            repository: "libretro/snes9x",
            revision: "204ea1c0b851f960cbf223075eb1c25641cb483c",
            notice: "© Gary Henderson, Jerremy Koot y colaboradores.",
            licenseFiles: ["License-Snes9x"]
        ),
        ThirdPartyComponent(
            name: "Genesis Plus GX",
            usedFor: "Sega Mega Drive",
            license: "Licencia de Genesis Plus GX (uso no comercial)",
            repository: "libretro/Genesis-Plus-GX",
            revision: "51348f65738b0c75f4b8b4488fbc67645e3769af",
            notice: "© Charles MacDonald y Eke-Eke. Partes © Nicola Salmoria y el equipo de MAME.",
            licenseFiles: ["License-GenesisPlusGX"]
        ),
        ThirdPartyComponent(
            name: "MoltenVK",
            usedFor: "Vulkan sobre Metal (Switch, GameCube, Wii y 3DS)",
            license: "Apache-2.0",
            repository: "KhronosGroup/MoltenVK",
            revision: "v1.4.2",
            licenseFiles: ["License-Apache-2.0"]
        ),
        ThirdPartyComponent(
            name: "rcheevos",
            usedFor: "Motor de los trofeos",
            license: "MIT",
            repository: "RetroAchievements/rcheevos",
            revision: "v12.5.0",
            licenseFiles: ["License-rcheevos"]
        ),
        ThirdPartyComponent(
            name: "gotd/td",
            usedFor: "Fuentes remotas de Telegram",
            license: "MIT",
            repository: "gotd/td",
            revision: "v0.167.3",
            licenseFiles: ["License-gotd-td"]
        ),
        ThirdPartyComponent(
            name: "go-faster/errors",
            usedFor: "Fuentes remotas de Telegram",
            license: "BSD-3-Clause",
            repository: "go-faster/errors",
            revision: "v0.8.0",
            licenseFiles: ["License-go-faster-errors"]
        ),
        ThirdPartyComponent(
            name: "Go",
            usedFor: "Runtime del puente de Telegram",
            license: "BSD-3-Clause",
            repository: "golang/go",
            revision: "go1.26.0",
            licenseFiles: ["License-Go"]
        ),
        ThirdPartyComponent(
            name: "Ryujinx",
            usedFor: "Base de MeloVertex (Switch)",
            license: "MIT",
            repository: "VertexSelection/MeloVertex",
            revision: "fcd0dc995d3c7e104bcd8a2a0f779d91227be324",
            notice: "© Ryujinx contributors. Incluido en el código de MeloVertex.",
            licenseFiles: ["License-MeloVertex"]
        ),
        ThirdPartyComponent(
            name: ".NET runtime",
            usedFor: "Runtime de MeloVertex (NativeAOT)",
            license: "MIT",
            repository: "dotnet/runtime",
            revision: "release/8.0",
            notice: "© .NET Foundation and Contributors.",
            licenseFiles: ["License-dotnet-runtime"]
        ),
        ThirdPartyComponent(
            name: "SDL2",
            usedFor: "Entrada y ventana de MeloVertex (Switch)",
            license: "zlib",
            repository: "VertexSelection/MeloVertex",
            revision: "fcd0dc995d3c7e104bcd8a2a0f779d91227be324",
            notice: "© Sam Lantinga. Binario precompilado incluido en MeloVertex.",
            licenseFiles: ["License-SDL2"]
        ),
        ThirdPartyComponent(
            name: "BreakpointJIT",
            usedFor: "Activación de JIT para Switch",
            license: "Sin licencia declarada",
            repository: "VertexSelection/MeloVertex",
            revision: "fcd0dc995d3c7e104bcd8a2a0f779d91227be324",
            notice: "Binario precompilado incluido en MeloVertex, sin archivo de licencia."
        ),
    ]
}

extension ThirdPartyComponent {
    /// GitHub "owner/name" of KernelPlay's own public source.
    static let kernelPlayRepository = "Barraca-Ship/KernelPlay"

    /// KernelPlay itself, linked to the exact commit this build came from. CI writes the commit
    /// into `KPSourceRevision` (Info.plist, from the `KP_SOURCE_REVISION` build setting); local
    /// builds without it link to `main`.
    static var kernelPlay: ThirdPartyComponent {
        let raw = Bundle.main.infoDictionary?["KPSourceRevision"] as? String ?? ""
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let revision = trimmed.isEmpty || trimmed.hasPrefix("$(") ? "main" : trimmed
        return ThirdPartyComponent(
            name: "KernelPlay",
            usedFor: "Esta app",
            license: "AGPL-3.0-or-later, con permiso adicional para tiendas de apps",
            repository: kernelPlayRepository,
            revision: revision,
            notice: "Código abierto. Puedes descargar, modificar y compilar el código exacto de esta versión.",
            licenseFiles: ["License-AGPL-3.0", "License-KernelPlay-AppStoreException"]
        )
    }
}

/// "Acerca de" page: app version, legal notice, KernelPlay's own license and the third-party
/// components with their licenses and a link to the exact source revision each build uses.
struct AboutLicensesView: View {
    var body: some View {
        List {
            Section {
                SettingsRow(
                    title: "KernelPlay",
                    subtitle: "Versión \(Self.appVersion)",
                    systemImage: "gamecontroller.fill",
                    color: .purple
                )
                NavigationLink {
                    ComponentLicenseDetailView(component: .kernelPlay)
                } label: {
                    ThirdPartyComponentRow(component: .kernelPlay)
                }
            }

            Section {
                Text(Self.legalNotice)
                    .font(.system(size: 13))
                    .foregroundStyle(KernelTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 2)
            } header: {
                Text("Aviso legal")
            }

            Section {
                ForEach(ThirdPartyComponent.all) { component in
                    NavigationLink {
                        ComponentLicenseDetailView(component: component)
                    } label: {
                        ThirdPartyComponentRow(component: component)
                    }
                }
            } header: {
                Text("Componentes de terceros")
            } footer: {
                Text(Self.sourceNotice)
            }
        }
        .kernelSettingsPage("Acerca de")
    }

    private static var appVersion: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        guard let build = info?["CFBundleVersion"] as? String, build != version else {
            return version
        }
        return "\(version) (\(build))"
    }

    private static let legalNotice = """
        KernelPlay no incluye juegos, BIOS, firmware ni claves de ninguna consola. Usa solo \
        copias que hayas extraído tú mismo de juegos y consolas que te pertenecen.

        Nintendo, PlayStation, Sega y el resto de marcas mencionadas pertenecen a sus \
        respectivos dueños. KernelPlay no está afiliado a ellos ni cuenta con su respaldo.
        """

    private static let sourceNotice = """
        Cada componente se distribuye bajo su propia licencia. Toca uno para leer el texto \
        completo de su licencia y abrir el código fuente de la versión exacta que usa esta app.
        """
}

private struct ThirdPartyComponentRow: View {
    let component: ThirdPartyComponent

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(component.name)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(KernelTheme.primaryText)
            Text("\(component.usedFor) · \(component.license)")
                .font(.system(size: 12))
                .foregroundStyle(KernelTheme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 4)
    }
}

/// One component: license, notice, link to the pinned source and the bundled license texts.
private struct ComponentLicenseDetailView: View {
    let component: ThirdPartyComponent

    var body: some View {
        List {
            Section {
                LabeledContent("Uso", value: component.usedFor)
                LabeledContent("Licencia", value: component.license)
                if let notice = component.notice {
                    Text(notice)
                        .font(.system(size: 13))
                        .foregroundStyle(KernelTheme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if let url = component.sourceURL {
                Section {
                    Link(destination: url) {
                        Label(
                            "\(component.repository) · \(component.revisionLabel)",
                            systemImage: "chevron.left.forwardslash.chevron.right"
                        )
                    }
                } header: {
                    Text("Código fuente")
                }
            }

            if !component.licenseFiles.isEmpty {
                Section {
                    ForEach(component.licenseFiles, id: \.self) { file in
                        NavigationLink {
                            LicenseTextView(resourceName: file)
                        } label: {
                            Text(LicenseTextView.title(for: file))
                        }
                    }
                } header: {
                    Text("Texto de la licencia")
                }
            }
        }
        .kernelSettingsPage(component.name)
    }
}

/// Full text of a license bundled from `Resources/Licenses/<name>.txt`.
private struct LicenseTextView: View {
    let resourceName: String

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                ForEach(Array(paragraphs.enumerated()), id: \.offset) { _, paragraph in
                    Text(paragraph)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(KernelTheme.primaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .textSelection(.enabled)
            .padding(16)
        }
        .kernelSettingsPage(Self.title(for: resourceName))
    }

    /// Paragraphs instead of one huge `Text`, so long licenses scroll smoothly.
    private var paragraphs: [String] {
        guard let url = Bundle.main.url(forResource: resourceName, withExtension: "txt"),
              let text = try? String(contentsOf: url, encoding: .utf8) else {
            return ["No se encontró el texto de esta licencia en la app. Consúltalo en el enlace al código fuente."]
        }
        return text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n\n")
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    private static let titles: [String: String] = [
        "License-KernelPlay-AppStoreException": "Permiso adicional de KernelPlay",
        "License-MeloVertex-ThirdParty": "Componentes de MeloVertex",
    ]

    static func title(for resourceName: String) -> String {
        if let title = titles[resourceName] { return title }
        let prefix = "License-"
        let name = resourceName.hasPrefix(prefix) ? String(resourceName.dropFirst(prefix.count)) : resourceName
        return name.replacingOccurrences(of: "-", with: " ")
    }
}
