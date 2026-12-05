# Auditoría completa de KernelPlay — 5 de diciembre de 2026

Alcance: los 178 archivos versionados (101 Swift, unas 30.000 líneas, más C/C++/ObjC++/Go/C#), el workflow de CI, los scripts de compilación de núcleos, `Info.plist`, entitlements y recursos.

Método: lectura estática del código (no se puede compilar iOS en Windows). Cada hallazgo indica su estado:

- **V**: verificado leyendo el código.
- **P**: probable. El código lo sugiere, pero hay que reproducirlo en un dispositivo.

No se ha modificado ningún archivo del proyecto. Este documento es el único archivo nuevo.

---

## 0. Resumen ejecutivo

KernelPlay es mucho más completa de lo habitual en un emulador iOS:

- 11 consolas, cada una con su núcleo real.
- Rebobinado con deltas XOR y run-ahead.
- Avance rápido por juego.
- 11 ranuras de save state con miniatura.
- Trucos.
- Netplay LAN.
- Emisión a la TV por AirPlay o HDMI y por navegador.
- Logros locales con modo creador.
- Skins compatibles con `.deltaskin`.
- Copias de seguridad.
- Spotlight y Handoff.
- Optimizador de rendimiento según la temperatura del dispositivo.

Lo que la separa de un producto premium no es la cantidad de funciones. Son cuatro carencias de base:

1. **Robustez del ciclo de vida y de los datos.**
   - El núcleo sigue ejecutándose en segundo plano.
   - Se puede perder progreso al suspender la app.
   - Un JSON dañado borra en silencio la biblioteca, los favoritos o el historial.
2. **Seguridad de red local.**
   - El servidor de subida Wi-Fi no tiene autenticación.
   - Hay fugas de credenciales en WebDAV y en los manifiestos.
3. **Pulido y accesibilidad casi inexistentes.**
   - El icono de la app está vacío.
   - Hay 354 tamaños de fuente fijos y solo 9 etiquetas de accesibilidad.
   - No hay localización y no hay onboarding.
4. **Canal de distribución sin decidir.** El proyecto mezcla funciones que solo son viables fuera del App Store: JIT con StikDebug, el núcleo de Switch, el escáner de canales de Telegram y núcleos GPL o de licencia no comercial.

### Métricas medidas

| Métrica | Valor | Lectura |
|---|---|---|
| `try?` | 252 | Errores tragados en silencio |
| Logging (`Logger`/`os_log`) | 0 | Sin diagnóstico posible en el dispositivo |
| `.font(.system(size:` | 354 | No hay Dynamic Type |
| `Color(red:` en línea | 88 | Tokens de diseño incompletos |
| `accessibilityLabel` | 9 | VoiceOver prácticamente inutilizable |
| Cadenas localizadas | 0 | Todo en español escrito en el código |
| `isExcludedFromBackup` | 0 | ROMs, BIOS y cachés van a la copia de iCloud |
| Tests | 1 target (VFS y parsers) | Persistencia, ZIP, biblioteca y UI sin tests |
| `@unchecked Sendable` | 22 | Concurrencia validada a mano |

---

## 1. Inventario: lo que ya existe (no se debe duplicar)

**Emulación**
- Avance rápido de 0,25× a 16× por juego. Muestra 1 de cada N fotogramas y se silencia el audio (`LibretroHost.cpp:1031-1034, 1118`).
- Rebobinado: anillo de deltas XOR, desactivado en hardcore, en netplay y con estados de más de 24 MB (`LibretroHost.cpp:974-1023`).
- Run-ahead de 0 a 4 fotogramas.
- Save states: rápido, automático y 9 numerados, con miniatura JPEG (`SaveStateManager.swift`).
- SRAM con escritura atómica cada 60 s y al pausar.
- Trucos (`CheatStore`, `CheatsSheet`).
- Filtros: none, scanlines, CRT y LCD, más nearest/linear (`MetalShaders.metal`).
- Capturas en PNG y grabación con ReplayKit.
- Netplay LAN para 2 jugadores con lockstep.
- TV: AirPlay o HDMI en una escena dedicada, y MJPEG más audio por navegador.
- Entrada:
  - Overlay táctil multitáctil y overlay de skin.
  - Hasta 4 mandos con remapeo por consola y hotkeys.
  - Vibración con CoreHaptics.
  - Puntero táctil para DS, 3DS y Wii.
- Opciones de núcleo por juego, elección de motor de PS1, escala de resolución y `GameOptimizer` según temperatura y modo de bajo consumo.

**Biblioteca y datos**
- Importación desde Archivos, "Abrir con", AirDrop, arrastrar y soltar, carpeta, URL, WebDAV, Google Drive, Dropbox, OneDrive, Wi-Fi, Telegram, Teldrive y manifiesto JSON.
- Detección de consola por extensión, carpeta y cabecera (GC, Wii, RVZ, CHD, ISO). Cola de "Pendientes" para casos ambiguos.
- ZIP propio con ZIP64; la ruta transversal (zip slip) ya está controlada.
- Metadatos: SteamGridDB, eShop, libretro-thumbnails, Wikipedia y Steam, con caché de 30 días.
- Historial: tiempo jugado, rachas, estados (jugando, completado...), recientes y más jugados.
- Colecciones inteligentes y manuales, incluida Favoritos.
- Copias de seguridad en zip (Saves, Skins y 2 archivos de ajustes) con subida a la nube.
- Logros locales sobre `rc_runtime`, packs incluidos, de usuario y de comunidad, y modo creador.

**Matriz consola–núcleo**

| Consola | Núcleo | ¿Necesita JIT? | Save states |
|---|---|---|---|
| GBA | mGBA | no | sí |
| SNES | Snes9x | no | sí |
| Mega Drive | Genesis Plus GX | no | sí |
| N64 | Mupen64Plus-Next | no | sí |
| PS1 | PCSX-ReARMed / SwanStation | no | sí |
| NDS | melonDS DS | no | sí |
| PSP | PPSSPP 1.20.4 | opcional (intérprete IR) | sí |
| 3DS | Azahar 2127.1 | recomendado | sí |
| GC / Wii | Dolphin iOS | obligatorio en la UI (sin JIT cae al intérprete con caché) | sí |
| Switch | MeloVertex (Ryujinx NativeAOT) | obligatorio | **no** (`melo_save_state` devuelve -1) |

---

## A. Problemas críticos

| ID | Descripción | Motivo | Beneficio | Dificultad | Archivos | Prioridad | Estado |
|---|---|---|---|---|---|---|---|
| A1 | El núcleo **no se pausa** al perder el foco ni al pasar a segundo plano: solo se pausan el renderer y el audio, y `run_thread` sigue llamando a `retro_run`. | Dolphin, Switch, Azahar y PPSSPP envían trabajo a la GPU en segundo plano, e iOS mata el proceso por ello. Además consume batería y la partida avanza sola durante una llamada o en el Centro de Control. | Evita cierres y pérdida de partida. | Baja | `LibretroCoreAdapter.swift:853-883`, `GameSessionView.swift:91-101` | **Crítica** | V |
| A2 | Se puede perder progreso al suspender la app: no hay `beginBackgroundTask`, el volcado de SRAM se lanza en un `Task` sin garantía de que termine, y no se escribe save state automático al pasar a segundo plano. | Si iOS cierra la app por falta de memoria (jetsam) estando en segundo plano, se pierde todo lo hecho desde el último autoguardado. | Progreso siempre a salvo. | Baja | `LibretroCoreAdapter.swift:861,882`, `GameplaySession.swift:211-231`, `KernelPlayApp.swift:65` | **Crítica** | V |
| A3 | Un JSON dañado **borra datos del usuario en silencio**: `load()` deja la lista vacía y el siguiente `persist()` la escribe encima. Afecta a la biblioteca, colecciones y favoritos, historial, ajustes, perfil, mapeos, hitos, archivos de sistema, catálogo y logros. | Un corte de batería o un disco lleno destruye datos sin aviso y sin forma de recuperarlos. | Integridad de los datos. | Media | `LocalLibrary.swift:287-305`, `CollectionStore.swift:96-103`, `PlayHistoryStore.swift:307`, `AppSettingsStore.swift:106`, `ProfileStore.swift:50`, `ControllerMappingStore.swift:132`, `KernelMilestones.swift:108`, `SystemFilesManager.swift:189`, `CatalogService.swift:421`, `AchievementPackStore.swift:219` | **Crítica** | V |
| A4 | El servidor de subida Wi-Fi no tiene PIN ni autenticación. Acepta cualquier `Content-Length`, no tiene timeout, escucha en todas las interfaces y envía `Access-Control-Allow-Origin: *`. | Cualquiera en la misma Wi-Fi puede llenar el disco o colar archivos (zip) en el importador. | Seguridad. | Baja | `WiFiTransferServer.swift:29-47,148-186,245` | **Crítica** | V |
| A5 | WebDAV filtra las credenciales: un `href` absoluto devuelto por el servidor se usa tal cual y se le añade `Authorization: Basic`. | Un servidor malicioso o comprometido puede robar el usuario y la contraseña. | Seguridad. | Baja | `RemoteFileSources.swift:76-83,116-119` | **Crítica** | V |
| A6 | El token Bearer o la cookie de un manifiesto JSON se aplica a **todos** los `romUrl` del manifiesto, sea cual sea su host. | El autor del manifiesto puede apuntar a su propio servidor y quedarse con el token. | Seguridad. | Baja | `CatalogService.swift:334-356`, `AppleURLSessionTransport.swift:654-669` | Alta | V |
| A7 | El extractor ZIP no limita los bytes escritos, no comprueba el CRC32 ni el espacio libre. | Un zip pequeño (bomba de descompresión) puede llenar el almacenamiento, y una ROM corrupta se acepta sin avisar. | Estabilidad. | Baja | `ZipArchiveExtractor.swift:197-248` | Alta | V |
| A8 | La pantalla se bloquea a mitad de partida cuando se juega con mando: no se usa `isIdleTimerDisabled` durante el juego. | Es un bug muy visible para cualquiera que use mando. | Experiencia básica. | Muy baja | `GameplaySession`, `LibretroCoreAdapter` (attach/detach) | Alta | V |
| A9 | Audio frágil: no observa `routeChangeNotification` ni `AVAudioEngineConfigurationChange`. Una interrupción `.began` no pausa el juego. Si `start()` falla, se queda en silencio toda la sesión. | Al conectar o desconectar AirPods se pierde el sonido o el tono cambia (44,1 ↔ 48 kHz). | Audio fiable. | Media | `CoreAudioOutput.swift:71,110,133,170-196` | Alta | V |
| A10 | El renderer mantiene el `lock` mientras espera `nextDrawable()` (hasta 1 s). Además, una sola `MTLTexture` se sobrescribe con `replace` mientras la GPU puede seguir leyéndola. | El hilo principal se congela (pausa, filtros, capturas). Hay tearing o parpadeo, y una TV lenta frena toda la emulación. | Fluidez y estabilidad. | Media | `MetalVideoRenderer.swift:430-485,556` | Alta | V |
| A11 | El arranque no se bloquea cuando falta JIT, firmware o `prod.keys`: `isBlockingLaunch` no se usa en ningún sitio. La comprobación de BIOS solo está en `GameDetailView`, así que Siri, Spotlight y el lanzamiento rápido se la saltan. | Pantalla negra o cuelgue en Switch, GC y Wii sin JIT. | Errores comprensibles. | Baja | `RuntimeStateModels.swift:263`, `GameSessionView.swift:917`, `MainTabView.swift:104-109` | Alta | V |
| A12 | Switch: los errores de arranque (firmware -20 a -23) y la salida del juego no llegan a Swift, porque `melo_start` devuelve 0 tras `pthread_create`. Si la parada tarda más de 15 s, Switch queda inutilizable hasta reiniciar la app, con posible uso de memoria ya liberada (el contexto de stream). | Pantalla negra mientras la app dice "running". | Estabilidad. | Media | `KernelMeloVertexAdapter.mm:590-611,684-763,797-836` | Alta | V (agente) / P (UAF) |
| A13 | Carrera entre importar y reescanear: `rescan()` se lanza en cada `scenePhase == .active` (incluido al cerrar el selector de archivos) y recorre `ROMs/_Pendientes` mientras `importFiles` aún está copiando. | Puede registrar archivos a medio copiar o duplicados. | Biblioteca fiable. | Baja | `KernelPlayApp.swift:60-63`, `LocalLibrary.swift:78-98,159-170,420-461` | Alta | P |
| A14 | **Licencias**: Genesis Plus GX y Snes9x tienen licencias que **prohíben el uso comercial**. Dolphin, PPSSPP, Azahar, melonDS, Mupen64Plus, SwanStation y PCSX-ReARMed son GPL. No hay NOTICE ni pantalla de licencias en la app. | La GPL obliga a ofrecer el código fuente y los avisos de copyright. Una versión de pago o con anuncios es incompatible con Snes9x y Genesis Plus GX. | Riesgo legal. | Baja (pantalla de licencias) / Media (cambiar núcleos) | `scripts/build_libretro_cores_ios.sh`, falta `Acknowledgements` | **Crítica** si es comercial | V |
| A15 | El icono de la app está vacío: `AppIcon.appiconset` no tiene `filename` ni PNG. | Bloquea la subida al App Store. En sideload el icono sale en blanco. | Imagen de marca. | Muy baja (requiere el arte) | `Resources/Assets.xcassets/AppIcon.appiconset/Contents.json` | **Crítica** | V |

---

## B. Mejoras importantes

| ID | Descripción | Motivo | Beneficio | Dificultad | Archivos | Prioridad |
|---|---|---|---|---|---|---|
| B1 | Las copias de seguridad están incompletas: no incluyen biblioteca, colecciones, historial y tiempo jugado, perfil, logros desbloqueados, packs, hitos ni ajustes. La restauración borra y luego copia (no es atómica) y no compara fechas. | Al reinstalar se pierde casi todo, aunque la cabecera del archivo promete "todo lo que crea el jugador". | Confianza. | Media | `BackupService.swift:123-184` | Alta |
| B2 | Las ROMs, la carpeta `SystemFiles` y las cachés se incluyen en la copia de iCloud. `CatalogCache` está en `Documents` (visible) y `ArtworkCache` en Application Support (no purgable). | Agota la cuota de iCloud y desordena la app Archivos. | Almacenamiento limpio. | Baja | `StorageLayout.swift:55-61` | Alta |
| B3 | La importación espera a la red: los metadatos se resuelven antes de insertar el juego. Sin conexión, la carátula queda como placeholder para siempre, y los fallos de red se cachean 3 días como "sin carátula". | Importar 200 ROMs deja la pantalla vacía mucho tiempo, y sin red la biblioteca queda fea de forma permanente. | Importación instantánea. | Media | `LocalLibrary.swift:256-272`, `ArtworkMetadataResolver.swift:51-53,172` | Alta |
| B4 | No hay soporte multidisco: `.cue` y `.m3u` se descartan como "no compatibles". Un `.bin` de PS1 sin su `.cue` no funciona en la mayoría de núcleos. | Muchos juegos de PS1 no se pueden jugar. | Compatibilidad. | Media | `Console.swift:189`, `LocalLibrary.swift:361-366` | Alta |
| B5 | Los save states no tienen cabecera (núcleo, versión, hash del juego, CRC). La escritura de hasta más de 100 MB se hace bajo `core_mutex` y, si falla, queda un `.tmp` huérfano. | Cargar un estado de otra versión o de otro motor de PS1 puede cerrar la app, y guardar congela la emulación. | Estados seguros y rápidos. | Media | `LibretroHost.cpp:1507-1519` | Alta |
| B6 | `supportsSaveStates` está fijado a `true` para todos los núcleos. En Switch eso produce un mensaje engañoso, y Dolphin ignora el resultado de `State::LoadAs`. | La UI promete algo que no puede cumplir. | Coherencia. | Baja | `EmulatorCoreProtocol.swift:32`, `KernelDolphinAdapter.mm:735-740` | Media |
| B7 | GC, Wii y Switch no tienen capturas ni miniaturas de estado, porque el renderer no recibe sus fotogramas. | Muestra "No se pudo capturar la pantalla" y los estados quedan sin imagen. | Paridad entre consolas. | Media | `MetalVideoRenderer.swift:364`, `SaveStateManager.swift:101-103` | Media |
| B8 | Falta un sistema de diagnóstico: hay 252 `try?` y ningún log. | Sin logs es imposible depurar en el dispositivo. | Soporte y calidad. | Media | Transversal; añadir un `Log.swift` con `os.Logger` | Alta |
| B9 | Los errores de arranque son genéricos ("kp_create_emulator_core devolvió error N") y no hay botón "Reintentar". | El usuario no sabe qué hacer. | Menos frustración. | Media | `LibretroCoreAdapter.swift:256,296`, `GameSessionView.swift:~971` | Alta |
| B10 | Netplay va por TCP en claro y sin código. Acepta estados de hasta 256 MB que se cargan en un núcleo nativo sin validar, y no limita los inputs remotos. | Un par hostil puede colgar la app o agotar la memoria. | Seguridad. | Media | `NetplaySession.swift:91-99,204-210,449-480` | Media |
| B11 | El servidor de TV no tiene autenticación, ni límite de clientes, ni timeout (cualquiera en la LAN ve y oye la partida). | Privacidad. | Privacidad. | Baja | `TVStreamServer.swift:84-85,333-382` | Media |
| B12 | La BIOS se da por "verificada" solo por su tamaño: el SHA-256 se calcula pero no se compara. Además, el hash se calcula en el hilo principal. | Muestra "BIOS verificada" con cualquier archivo y congela la UI con firmwares grandes. | Diagnóstico real. | Baja | `SystemFilesManager.swift:92-141` | Media |
| B13 | Si una fuente de catálogo falla, sus juegos desaparecen de la caché. | Se pierde la biblioteca remota por un fallo de red puntual. | Robustez. | Baja | `CatalogService.swift:366-377` | Media |
| B14 | El identificador del juego depende de su ruta y reimportar crea "Juego (2)". Al renombrar el archivo se pierden los saves. | Duplicados y saves huérfanos. | Biblioteca limpia. | Media | `LocalLibrary.swift:343-401` | Media |
| B15 | La vibración deja de funcionar tras un reset (`lastIntensity` no se limpia) y sigue vibrando con el juego en pausa. | Bug visible. | Pulido. | Muy baja | `RumbleService.swift:73,106,127-129` | Media |
| B16 | Las hotkeys solo funcionan con el botón Options, los gatillos L2/R2 son solo digitales y el puerto analógico 2 devuelve 0. | Muchos mandos MFi no pueden usar avance rápido ni rebobinado, y los juegos con gatillos analógicos no reciben presión. | Compatibilidad con mandos. | Media | `ControllerInputManager.swift:187-262,345-352` | Media |
| B17 | `kp_audio_ring_reset` escribe estado del consumidor desde el hilo principal mientras el hilo de render lo lee (carrera de datos). | Clics o audio antiguo repetido. | Audio limpio. | Baja | `SPSCAudioRingBuffer.c:87-97`, `CoreAudioOutput.swift:107,126,155` | Media |
| B18 | Cadena de suministro del CI: <ul><li>MoltenVK sin checksum.</li><li>rcheevos fijado por tag.</li><li>`go mod tidy` dentro del CI.</li><li>Actions sin SHA.</li><li>Binarios `BreakpointJIT` y `SDL2` precompilados de terceros.</li><li>`codesign … \|\| true`.</li><li>Las claves de caché de los núcleos libretro no incluyen el hash del script.</li><li>No hay `concurrency`.</li></ul> | Reproducibilidad y seguridad. | Builds fiables. | Baja | `.github/workflows/build-ios.yml`, `scripts/*.sh` | Media |
| B19 | Dolphin: <ul><li>Cachea bloques incompletos tras una lectura corta.</li><li>Está marcado `canUnloadCleanly: true` pese a tener estado global.</li><li>Usa `dispatch_sync(main)` en `start`.</li><li>Tiene fijos 60 fps, 48 kHz y 640×480.</li></ul> | Lecturas fallidas permanentes y riesgo al cambiar de juego. | Estabilidad. | Media | `KernelDolphinHooks.cpp:69-95`, `Console.swift:107`, `KernelDolphinAdapter.mm:537,645-650` | Media |
| B20 | Un pack de logros se activa por título aunque el hash de la ROM no coincida. | Desbloqueos falsos en otra región o revisión. | Logros fiables. | Muy baja | `AchievementPack.swift:60-68` | Media |
| B21 | Queda código muerto de RetroAchievements (`rc_client`, `kp_ra_server_call`) y `MockStreamVFS`. El README dice "Fase 1" y "0 bytes en reposo", lo que ya no es cierto. | Deuda técnica y documentación engañosa. | Claridad. | Baja | `KPRetroAchievementsBridge.c:132-149`, `README.md` | Baja |

---

## C. Mejoras visuales

| ID | Descripción | Motivo | Beneficio | Dificultad | Archivos | Prioridad |
|---|---|---|---|---|---|---|
| C1 | Icono de la app real, con variantes oscura y tintada (iOS 18), y pantalla de inicio con logo. | Es la primera impresión y bloquea la publicación. | Marca. | Muy baja (falta el arte) | `AppIcon.appiconset`, `LaunchBackground` | **Crítica** |
| C2 | Sistema de tipografía con `Font.TextStyle` y `@ScaledMetric`, tokens de espaciado (4/8/12/16/24/32) y colores en el catálogo de assets. Elimina los 354 tamaños fijos y los 88 `Color(red:)`. | No hay Dynamic Type y cada pantalla usa sus propios valores. | Coherencia y accesibilidad. | Media (mecánico pero amplio) | `KernelTheme.swift` y todas las vistas | Alta |
| C3 | Un `KernelScreenHeader` compartido y un único presentador de Ajustes, en lugar de 5 engranajes y 5 cabeceras duplicadas. | Código y estilo repetidos. | Consistencia. | Baja | `HomeView:173`, `ConsolesView:31`, `AchievementsView:44`, `CollectionsView:28`, `SearchView:41` | Media |
| C4 | Menú de pausa rediseñado en tres secciones (Juego / Pantalla / Avanzado), con Reanudar y Salir siempre visibles y la telemetría tras un botón "Info". | Hoy son más de 340 líneas en un solo scroll con más de 15 `@State`. | Claridad durante el juego. | Media | `GameSessionView.swift:~435-780` | Alta |
| C5 | Lenguaje no técnico: sustituir "Precargando cabecera en streaming", "Cabecera pineada en caché circular" y "manifiesto JSON local". | Jerga interna mostrada al usuario. | Profesionalidad. | Muy baja | `GameSessionView.swift:~157,~415`, `SearchView.swift:~59` | Alta |
| C6 | Reproductor: <ul><li>`.defersSystemGestures(on: .bottom)`.</li><li>Botones de 44 pt como mínimo (hoy de 26 a 36).</li><li>Fundido del overlay y aviso al conectar un mando.</li><li>Distribución vertical según la proporción de cada consola (hoy es un 0,56 fijo).</li></ul> | Salidas accidentales con el gesto de inicio y botones difíciles de pulsar. | Ergonomía. | Baja | `GameSessionView.swift:103-104,213-221,262-374`, `TouchControllerOverlay.swift` | Alta |
| C7 | Accesibilidad: <ul><li>Etiqueta obligatoria en `KernelGlassCircleButton`.</li><li>Respetar Reduce Motion (21 animaciones).</li><li>Rasgo `isSelected` en los chips.</li><li>VoiceOver en las tarjetas de juego.</li></ul> | VoiceOver lee "gearshape.fill". | Inclusión (Apple lo valora en la revisión). | Baja-Media | `KernelComponents.swift:87-110`, `TrophyDesign.swift`, `AchievementToastCenter.swift` | Alta |
| C8 | Arquitectura de información: fusionar Consolas, Colecciones y Buscar en una pestaña "Biblioteca" (segmentos + `.searchable`), mover packs y creador a una subpantalla de Logros, y agrupar los 15 enlaces de Ajustes. | Hay tres formas de recorrer lo mismo y Buscar duplica la búsqueda de la cuadrícula. | Navegación más simple. | Media-Alta (**riesgo**: cambia la navegación; pedir aprobación) | `MainTabView.swift`, `Browse/`, `Consoles/`, `Collections/`, `Search/` | Media |
| C9 | Modo oscuro deliberado: declarar `UIUserInterfaceStyle = Dark` en `Info.plist` y quitar los 7 `.preferredColorScheme(.dark)` repartidos por las vistas. | Hoy el modo oscuro está forzado vista a vista y la barra de pestañas se rompería en modo claro. | Coherencia. | Baja | `MainTabView.swift:32-56,~110`, `GameDetailView.swift:604,650,696` | Baja |
| C10 | iPad: distribución con `horizontalSizeClass` en lugar de la de iPhone estirada. | El iPad está declarado como compatible. | Calidad en iPad. | Media | Vistas principales | Baja |

---

## D. Nuevas funcionalidades

| ID | Qué hace | Problema que resuelve | Cómo mejora la experiencia | Dificultad | Limitaciones técnicas | Prioridad |
|---|---|---|---|---|---|---|
| D1 | **Onboarding de primer uso**: 3 pasos (qué es, cómo importar, qué son las BIOS) y una pantalla vacía guiada. | Un usuario nuevo no sabe por dónde empezar y descubre la BIOS al fallar. | Primer minuto sin fricción. | Baja | Ninguna | Alta |
| D2 | **Centro de archivos del sistema**: estado por consola (indicadores en Consolas), lista de archivos esperados con sus hashes conocidos, importación directa y avisos al importar un juego. | La BIOS se descubre tarde y la "verificación" no es real. | Configuración clara. | Media | Solo se incluyen hashes de referencia, nunca los archivos. Las tablas de hashes deben ser de fuente redistribuible. | Alta |
| D3 | **Identificación por hash** (CRC32/SHA-1) contra una base local: título exacto, región, carátula correcta y detección de duplicados. | Hoy se empareja solo por nombre de archivo limpio. "Disc 1" y "Disc 2" colisionan. | Biblioteca precisa. | Media | Hay que revisar la licencia de la base (las DAT de No-Intro y Redump tienen condiciones). Alternativa: libretro-database. Hashear ISOs de GC/PS2 es lento, se haría en segundo plano. | Alta |
| D4 | **Modo Juego de iOS 18** (`GCSupportsGameMode`). | Latencia de los mandos Bluetooth y actividad en segundo plano. | Menos latencia sin escribir código. | Muy baja | Solo iOS 18+ | Alta |
| D5 | **Sincronización de partidas**: subida incremental de saves y estados a los proveedores que ya están integrados (Drive, Dropbox, OneDrive) o a iCloud Drive. | Cambiar de dispositivo o reinstalar hace perder las partidas. | Continuidad. | Alta | iCloud necesita una cuenta de desarrollador de pago y el entitlement correspondiente, y en sideload con cuenta gratuita no hay iCloud. Hay que resolver conflictos (por fecha y hash). | Media |
| D6 | **Perfiles de configuración por consola** con herencia global → consola → juego. | Hoy solo hay ajustes globales o por juego. | Configurar una vez para toda una consola. | Media | Hay que migrar `GameplaySettingsStore`. | Media |
| D7 | **Widgets y App Intents**: "Continuar jugando" en la pantalla de inicio y Atajos de Siri ampliados. | `QuickLaunch` ya existe, pero no se ve fuera de la app. | Volver al juego en 1 toque. | Media | Hace falta un App Group (entitlement) para compartir datos con el widget. | Media |
| D8 | **Gestión de almacenamiento**: espacio por consola, limpieza de cachés y estados antiguos, y ROMs sin jugar. | Las ROMs de GC, Wii y Switch ocupan GB. | Control del espacio. | Baja | Ninguna | Media |
| D9 | **Opciones de imagen**: escalado entero, proporciones 4:3, 8:7 y estirada, y más shaders (por ejemplo, LCD con ghosting en GBA). | Hoy solo se ajusta a la pantalla con 4 filtros. | Imagen nítida y fiel. | Media | Los shaders complejos tienen coste de GPU en iPhones antiguos. | Media |
| D10 | **Remapeo por juego** y perfiles de mando. | Hoy solo hay remapeo por consola. | Comodidad. | Baja | Ninguna | Baja |
| D11 | **Teclado y ratón** (`GCKeyboard`/`GCMouse`). | Uso en iPad con teclado. | Más plataformas. | Media | Poco útil en iPhone. | Baja |
| D12 | **Carátula personalizada y notas por juego**. | Juegos sin carátula o con una incorrecta. | Personalización. | Baja | Ninguna | Baja |
| D13 | **Pantalla "Acerca de y licencias"**. | Obligación de la GPL y de otras licencias. | Cumplimiento legal. | Muy baja | Ninguna | **Crítica** |

---

## E. Optimizaciones técnicas

| ID | Descripción | Beneficio | Dificultad | Archivos | Prioridad |
|---|---|---|---|---|---|
| E1 | Renderer: no mantener el `lock` durante `nextDrawable`, usar un anillo de 3 texturas o un semáforo y dibujar la TV de forma independiente. | Elimina congelaciones y tearing. | Media | `MetalVideoRenderer.swift` | Alta |
| E2 | Control dinámico de la frecuencia de audio (±0,5 % según el llenado del buffer) y un prebuffer de 2 callbacks. | Elimina clics y desincronización de audio y vídeo. | Media | `SPSCAudioRingBuffer.c`, `CoreAudioOutput.swift` | Alta |
| E3 | Ritmo de fotogramas sincronizado con la pantalla (`CAMetalDisplayLink`, iOS 17) en lugar de `sleep_until`, para ProMotion, PAL y 59,73 Hz. Hay que medirlo antes de cambiarlo. | Fluidez sin tirones. | Alta | `LibretroHost.cpp:1144-1155` | Media |
| E4 | PSP Vulkan: hacer el intercambio RGBA→BGRA en el shader, evitar la doble copia y poner timeout a `vkWaitForFences`. | Menos CPU y batería en PSP. | Media | `LibretroVulkanFrontend.mm:701,731-734` | Media |
| E5 | Inicio y búsqueda: un `HomeViewModel` que precalcule las estanterías y una búsqueda con debounce que no filtre todo el catálogo en cada `body`. | Interfaz fluida con bibliotecas grandes. | Baja-Media | `HomeView.swift:16-117`, `SearchView.swift:18-27` | Alta |
| E6 | Imágenes: reducir el tamaño al decodificar (`CGImageSourceCreateThumbnailAtIndex`), deduplicar descargas en curso y una caché de disco LRU de unos 200 MB en Caches. | Menos memoria y menos red. | Media | `ArtworkImageLoader.swift:49-87` | Alta |
| E7 | Persistencia con escritura diferida (debounce) fuera del hilo principal, dentro del `JSONFileStore` genérico de A3. | La UI no se bloquea al guardar. | Media | Todos los stores | Alta |
| E8 | Memoria: liberar el buffer de rebobinado y el de run-ahead ante un aviso de memoria, y limitar el avance rápido según la temperatura. | Menos cierres por falta de memoria en iPhones de 4 a 6 GB. | Baja | `MemoryDietManager.swift:53-57`, `GameOptimizer.swift` | Media |
| E9 | Guardar los estados de mandos conectados al conectarse en vez de llamar a `GCController.controllers()` en cada fotograma. | Menos asignaciones de memoria por fotograma. | Baja | `ControllerInputManager.swift:187-225` | Baja |
| E10 | Dividir archivos grandes: `GameSessionView` (1.179 líneas) en `PlayerViewModel`, `PauseMenuView` y `PlayerOverlayButtons`; también `GameDetailView` (805) y `AddGamesView` (739). | Mantenibilidad y menos recálculos de vista. | Media | `Features/Player`, `GameDetail`, `Settings` | Media |
| E11 | Tests nuevos: `JSONFileStore` (corrupción), ZIP (bomba, slip, CRC), clasificación de `LocalLibrary`, validación de URLs WebDAV y manifiestos, y el anillo de audio. | Red de seguridad para las fases siguientes. | Media | `Tests/` (target nuevo) | Alta |
| E12 | CI: grupo `concurrency`, hash del script en las claves de caché, fijar SHAs, checksum de MoltenVK y un `permissions:` mínimo. | Builds reproducibles. | Baja | `build-ios.yml`, `scripts/` | Media |

---

## F. Ideas diferenciales

| ID | Idea | Por qué diferencia | Dificultad | Se apoya en |
|---|---|---|---|---|
| F1 | **Rebobinado visual**: al mantener el botón aparece una tira de miniaturas que se puede recorrer, en lugar del rebobinado "a ciegas". | Ningún emulador iOS conocido lo ofrece así. | Media | Anillo XOR existente más miniaturas cada N capturas |
| F2 | **Línea temporal de la partida**: save states, capturas, logros y clips en una cronología por juego ("Tu historia en Zelda"). | Convierte el historial en algo emocional. | Media | `SaveStateManager`, `ScreenshotService`, `PlayHistoryStore`, logros |
| F3 | **Reanudación instantánea universal**: el autoguardado al salir o pasar a segundo plano más "Continuar" en Inicio, widget y Siri arranca en el punto exacto. | La experiencia de "consola portátil" que esperan los usuarios. | Baja-Media | A2, `QuickLaunch`, D7 |
| F4 | **Modo fiesta**: un asistente que configura TV, mandos y netplay LAN en un paso. | Ya están todas las piezas, solo falta unirlas. | Media | `ExternalDisplayManager`, `TVStreamServer`, `NetplaySession` |
| F5 | **Retos locales**: desafíos con cronómetro (speedrun) y retos semanales a partir de los packs de logros y el creador. | Da valor al sistema de logros propio sin depender de servicios externos. | Media | `LocalAchievementsRuntime`, `AchievementCreator` |
| F6 | **Perfiles de rendimiento compartibles**: `GameOptimizer` genera un "informe del juego en tu iPhone" exportable al catálogo de la comunidad, igual que los packs. | Ajustes óptimos por modelo de iPhone sin experimentar. | Media | `GameOptimizer`, `community/` |
| F7 | **Skins adaptativas**: el color del overlay táctil se toma de la carátula. | Identidad visual propia. | Baja | `ColorExtractor`, `TouchControllerOverlay` |
| F8 | **Asistente de importación inteligente**: agrupa .bin, .cue y .m3u en multidisco, detecta región y avisa de la BIOS que falta en el mismo flujo. | Elimina el principal punto de frustración. | Media | B4, D2, D3 |

---

## G. Funcionalidades existentes: cómo llevarlas a otro nivel

| Funcionalidad | Estado actual | Salto de calidad propuesto |
|---|---|---|
| Rebobinado | Funciona, a ciegas, sin gestión de memoria | F1 (visual) y liberación ante avisos de memoria (E8) |
| Avance rápido | Mudo, sin límite por temperatura | Audio opcional acelerado con corrección de tono y limitación por temperatura y bajo consumo |
| Save states | 11 ranuras con miniatura | Cabecera validada (B5), miniaturas en todos los núcleos (B7), nombres y notas, exportar y compartir, guardado automático al pasar a segundo plano (A2) |
| Controles táctiles | Medidas fijas, hápticos fijos | Editor de distribución (posición, escala y opacidad), hápticos configurables, zonas de 44 pt y fundido al conectar un mando |
| Mandos | Hotkeys con Options | Combinación de hotkeys configurable, gatillos analógicos, remapeo por juego y aviso de conexión |
| Biblioteca | Rica, pero bloqueada por la red y emparejada por nombre | Inserción inmediata con enriquecimiento posterior (B3), hashes (D3), multidisco (B4) y duplicados (B14) |
| Inicio | Estanterías recalculadas en cada render | `HomeViewModel` (E5), tarjeta de primer uso (D1) y "Continuar" con reanudación instantánea (F3) |
| Copias de seguridad | Parciales | Incluir todos los datos, restauración atómica, copia automática periódica y verificación (B1) |
| Archivos del sistema | Verificación solo por tamaño | Hashes reales y un centro por consola (D2) |
| Logros locales | Completo | Coincidencia estricta por hash (B20), incluirlos en la copia de seguridad, retos (F5) |
| TV y netplay | Funcionan en LAN sin protección | Código de emparejamiento o PIN, límites y modo fiesta (F4) |
| Errores | `localizedDescription` sin más | Un enum `PlayerError` con mensaje, acción recomendada (Reintentar, Abrir BIOS, Cambiar núcleo) y registro en el log |
| Optimizador | Decide al arrancar | Reaccionar a la temperatura en tiempo real sin que el avance rápido o el rebobinado bajen la calidad por error (`GameOptimizer.swift:301`) |

---

## H. Análisis competitivo

Basado en conocimiento general del mercado. No se han verificado las versiones actuales de cada app.

- **Delta** (App Store): destaca por su simplicidad extrema, el ecosistema de skins `.deltaskin` (KernelPlay ya lo importa) y la sincronización de partidas con la nube. *Lección*: menos opciones a la vista y potencia en segundo nivel.
- **RetroArch**: tiene la máxima potencia (shaders, núcleos, opciones), pero una UX hostil. *Lección*: la potencia de RetroArch con la cara de Delta, mediante perfiles y valores por defecto inteligentes.
- **Manic EMU, Folium y Provenance**: bibliotecas visuales cuidadas y multisistema. *Lección*: carátulas y metadatos impecables como estándar mínimo.
- **PPSSPP, Gamma, MeloNX y DolphiniOS**: emuladores de un solo sistema muy optimizados; los dos últimos solo por sideload con JIT. *Lección*: rendimiento y estabilidad por encima de todo en los sistemas pesados.

**Ventaja actual de KernelPlay**: 11 consolas en una sola app, logros locales con creador, TV por navegador, netplay LAN, rebobinado y run-ahead en el mismo producto.

**Lo que le falta frente a la competencia**: pulido, accesibilidad, sincronización, onboarding y fiabilidad del ciclo de vida.

---

## I. Seguridad, privacidad y App Store

### Decisión previa necesaria: canal de distribución

| Elemento | App Store | Sideload / marketplace alternativo (UE, AltStore) |
|---|---|---|
| JIT con StikDebug, `csops` (API no pública) | ❌ rechazo | ✅ |
| Switch (`prod.keys`, firmware) | ❌ riesgo legal alto (Nintendo actuó contra Yuzu y Ryujinx en 2024) | ⚠️ riesgo legal |
| Escáner de canales de Telegram con pool de bots, Teldrive, descarga desde cualquier URL | ❌ guías 4.7 y 5.2 (facilitar piratería); posible incumplimiento de los términos de Telegram | ⚠️ |
| Núcleos GPL distribuidos por un tercero | ⚠️ conflicto con los términos de la App Store (caso VLC); posible retirada a petición de los autores | ✅ publicando el código fuente |
| Snes9x y Genesis Plus GX | ❌ si la app es de pago, con anuncios o con suscripción | ❌ si es comercial |
| `Info.plist` menciona "StikDebug" (`Info.plist:69`) | ❌ | ✅ |
| Falta `PrivacyInfo.xcprivacy` (UserDefaults, marcas de tiempo de archivos, espacio en disco) | ❌ la subida se rechaza | Recomendado |
| `extended-virtual-addressing` | Activar la capacidad en el App ID | Las herramientas de firma pueden eliminarla |
| `CFBundleDocumentTypes` con `public.data` | ⚠️ conviene declarar `UTImportedTypeDeclarations` por extensión | OK |
| Nombres de consolas como marca | Uso descriptivo ("compatible con"), sin logos ni marcas en el nombre de la app | Igual |
| Aviso legal sobre ROMs y BIOS propias | Necesario en la app | Recomendado |

**Recomendación**: dos variantes de compilación por flag (`KP_APPSTORE` / `KP_SIDELOAD`) desde el mismo código.

- **App Store**: núcleos sin JIT y con licencia compatible, sin Switch ni fuentes tipo Telegram o Teldrive, y sin referencias a JIT.
- **Sideload**: todo lo actual.

Esto evita mantener dos proyectos.

### Privacidad
- Los títulos de las ROMs se envían a 5 servicios externos (SteamGridDB, eShop, Wikipedia, Steam, GitHub) sin aviso ni consentimiento. Hay que reflejarlo en la etiqueta de privacidad y añadir un interruptor "Buscar carátulas en internet".
- Las credenciales están bien guardadas en el Keychain (`AfterFirstUnlockThisDeviceOnly`), pero los resultados de `SecItemAdd` se ignoran.
- No hay secretos escritos en el repositorio. Los client IDs de OAuth son públicos y se usa PKCE.

---

## J. Plan de acción por fases

Orden por impacto, dificultad y dependencias. Cada tarea indica los hallazgos que resuelve.

### FASE 1: errores y problemas críticos (bajo riesgo, sin cambios de diseño)
1. **Ciclo de vida de la partida**: pausar el núcleo al perder el foco, `beginBackgroundTask` con volcado de SRAM y estado automático, e `isIdleTimerDisabled`. → A1, A2, A8
2. **`JSONFileStore<T>` genérico**: versión del esquema, cuarentena `.corrupt-<fecha>`, escritura atómica fuera del hilo principal y errores registrados en el log. Migrar los 11 stores. → A3, E7 (requisito de B1)
3. **Seguridad de red**: PIN o token en la subida Wi-Fi con límites y timeout; WebDAV solo al mismo origen; token del manifiesto solo para su origen. → A4, A5, A6
4. **ZIP seguro**: límite de bytes, CRC32 y comprobación de espacio libre. → A7
5. **Bloqueo de arranque** con `isBlockingLaunch` en `GameSessionView`, cubriendo también Siri y Spotlight. → A11
6. **Serializar importación y reescaneo**, saltando `_Pendientes` y usando la extensión `.part` durante la copia. → A13
7. **Audio robusto**: cambio de ruta y de configuración, pausar ante interrupciones y reintentar el arranque del motor. → A9, B17
8. **Renderer**: no mantener el lock durante `nextDrawable` y triple buffer. → A10, E1
9. **Switch**: propagar al usuario los errores de arranque y de salida. → A12 (requiere probarlo en un dispositivo)
10. **Pantalla "Acerca de y licencias"** y aviso legal. → A14, D13

### FASE 2: arquitectura y estabilidad

> Ampliada y reordenada en `docs/FASE2-PLAN.md` para el modelo elegido: AGPLv3, App Store y compras dentro de la app.

1. `os.Logger` por subsistema y pantalla de diagnóstico exportable. → B8
2. `PlayerError` con acciones y botón Reintentar. → B9
3. Save states con cabecera y E/S fuera del lock; capacidades por núcleo. → B5, B6
4. Copias de seguridad completas con restauración atómica; exclusión de la copia de iCloud. → B1, B2
5. Importación no bloqueante con enriquecimiento en segundo plano. → B3, B13
6. Nuevo target de tests. → E11
7. Dividir `GameSessionView` y `GameDetailView`. → E10
8. Endurecer el CI. → B18, E12
9. Variantes de compilación App Store y Sideload (si se elige el App Store). → I

### FASE 3: interfaz y experiencia de usuario
1. Icono y pantalla de inicio. → C1 (necesita el arte del usuario o un diseño propuesto)
2. Tokens de diseño, Dynamic Type y colores. → C2, C3
3. Accesibilidad. → C7
4. String Catalog en español (base) e inglés, y lenguaje no técnico. → C5
5. Reproductor: gestos, 44 pt, aviso de mando y distribución por consola. → C6
6. Menú de pausa rediseñado. → C4
7. Onboarding y pantalla vacía guiada. → D1
8. Consolidar la navegación. → C8 (con aprobación previa)

### FASE 4: evolución de las funcionalidades existentes
Por orden:
1. Editor de controles táctiles.
2. Mandos: hotkeys, analógicos y vibración. → B15, B16
3. Multidisco. → B4
4. Centro de BIOS con hashes. → D2, B12
5. Duplicados e identificación por hash. → B14, D3
6. `HomeViewModel` y búsqueda. → E5
7. Imágenes. → E6
8. Logros por hash estricto. → B20
9. Netplay y TV con PIN. → B10, B11
10. Capturas en GC, Wii y Switch. → B7

### FASE 5: nuevas funcionalidades
1. Modo Juego. → D4
2. Reanudación instantánea universal. → F3
3. Widgets y App Intents. → D7
4. Gestión de almacenamiento. → D8
5. Perfiles por consola. → D6
6. Opciones de imagen. → D9
7. Sincronización de partidas. → D5
8. Rebobinado visual. → F1
9. Línea temporal. → F2
10. Modo fiesta. → F4

### FASE 6: optimización avanzada y pulido final
1. Control dinámico de la frecuencia de audio. → E2
2. Ritmo de fotogramas con `CAMetalDisplayLink`. → E3
3. PSP Vulkan. → E4
4. Memoria y temperatura. → E8
5. Polling de mandos. → E9
6. Perfilado en dispositivos reales con Instruments.
7. iPad. → C10
8. Retos y perfiles compartibles. → F5, F6

---

## K. Cómo se verificará cada cambio

- **En local (Windows)**: tests nativos de CloudStreamVFS con `scripts/test-windows.ps1` (CMake + ctest) y `go test` del puente de Telegram.
- **En el CI (GitHub Actions, macOS)**: compilación de Swift, `xcodebuild test` en el simulador y generación del IPA. El workflow se lanza con cada push a `main` y con cada pull request. Lo recomendable es trabajar en una rama y abrir un PR por fase.
- **En un dispositivo (lo hace el usuario)**: segundo plano y llamadas, AirPods, JIT, Switch, Dolphin, rendimiento y temperatura. El CI no puede cubrir estos casos. Cada fase incluirá una lista corta de comprobaciones manuales.
- Los hallazgos marcados como **P** necesitan reproducirse en un dispositivo antes de darlos por resueltos.
