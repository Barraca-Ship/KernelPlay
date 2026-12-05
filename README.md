# KernelPlay (iOS Cloud-Streaming Launcher & Multi-Console Emulator)

**KernelPlay** es una aplicación nativa para iOS (`.ipa`) diseñada en SwiftUI + C/C++/C# (.NET 8 / LibHac) para ejecutar juegos en streaming desde la nube o servidor propio mediante caché circular LRU en disco (`Library/Caches/CloudStreamCache/`), garantizando **0 bytes de ROMs en reposo** al cerrar cada partida y separando las partidas guardadas (`Documents/Saves/`), keys/BIOS (`Documents/SystemFiles/`) y caché de shaders (`Library/Application Support/ShaderCache/`).

## Estado actual: Fase 1 completada
- Estructura modular XcodeGen (`project.yml`) + entitlements (`increased-memory-limit`, `extended-virtual-addressing`).
- Contratos principales: `EmulatorCoreProtocol`, `StreamVFSProtocol` y esquema de estado JIT/caché (`RuntimeStateModels`).
- Modelos y validación de formatos (`Console`, `Game`, `GameCollection`, `CatalogManifest`, `SystemKeyRequirement`), bloqueando compresión sólida (`.zip`, `.rar`, `.7z`, `.nsz`) en streaming.
- Design System inspirado en Kernel (`KernelTheme`, `ColorExtractor` con CoreImage, `ArtworkImageLoader` con purga ante memory warning).
- Vistas completas SwiftUI: `HomeView` (Inicio: continuar, historias por terminar, añadidos), `ConsolesView` + `ConsoleHubView`, `LibraryGridView`, `AchievementsView` (hitos KernelPlay), `SearchView`, `CollectionsView`, `GameDetailView`, `SettingsView`, `SystemFilesView` (`UIDocumentPickerViewController`) y `GameSessionView` (preflight + overlay de pausa con telemetría).

## Cómo generar el proyecto Xcode en macOS
```bash
brew install xcodegen
xcodegen generate
open KernelPlay.xcodeproj
```

> **Aviso legal:** Este repositorio no contiene claves de cifrado (`prod.keys`, `aes_keys.txt`), firmware ni archivos BIOS de ninguna consola. El usuario debe importar sus volcados legales desde **Ajustes > Archivos del sistema**.

## Licencia

KernelPlay es software libre bajo la **GNU Affero General Public License v3.0 o posterior** ([`LICENSE`](LICENSE)), con un permiso adicional para distribuirlo en tiendas de apps que solo cubre el código propio ([`LICENSING.md`](LICENSING.md)).

Los núcleos de emulación y las bibliotecas de terceros mantienen su propia licencia. La lista, con la revisión exacta de cada uno y los textos completos, está en [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md) y en la app, en **Ajustes > Acerca de**.
