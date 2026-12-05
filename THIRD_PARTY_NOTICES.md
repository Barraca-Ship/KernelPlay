# Third-party notices

KernelPlay bundles the components below. Each one stays under its own license; KernelPlay's own license and its App Store permission (see [`LICENSING.md`](LICENSING.md)) do not change that.

- **Source**: every component is built from the public repository and the exact revision listed here. The build scripts in [`scripts/`](scripts) fetch these revisions and apply KernelPlay's changes. Those changes live in this repository: the build scripts themselves, [`scripts/ppsspp_patch/`](scripts/ppsspp_patch) and the core adapters in [`Modules/CoreAdapters/`](Modules/CoreAdapters).
- **License texts**: the files named in the "Text" column are in [`Resources/Licenses/`](Resources/Licenses). They ship inside the app and appear in Settings > About.
- **Copyright**: where a component's license file names its copyright holders, that file is shipped verbatim. For the other components, the copyright notices are the ones in the source files at the linked revision.

Keep this file in sync with `ThirdPartyComponent.all` in `KernelPlay/Features/Settings/AboutLicensesView.swift` and with the revisions pinned in `scripts/` and `.github/workflows/build-ios.yml`.

## Emulation engines

| Component | Used for | License | Source (pinned revision) | Text |
|---|---|---|---|---|
| Dolphin (iOS fork) | GameCube, Wii | GPL-2.0-or-later | [OatmealDome/dolphin-ios @ 7cac5416](https://github.com/OatmealDome/dolphin-ios/tree/7cac54161659421ed95c2cd1c0b0746539a4cd38) | `License-GPL-2.0.txt` |
| Azahar | Nintendo 3DS | GPL-3.0 | [azahar-emu/azahar @ 2127.1](https://github.com/azahar-emu/azahar/tree/2127.1) | `License-GPL-3.0.txt` |
| PPSSPP | PSP | GPL-2.0-or-later | [hrydgard/ppsspp @ v1.20.4](https://github.com/hrydgard/ppsspp/tree/v1.20.4) | `License-GPL-2.0.txt` |
| melonDS DS | Nintendo DS | GPL-3.0 | [JesseTG/melonds-ds @ f394adba](https://github.com/JesseTG/melonds-ds/tree/f394adbacb5722ee97c1b37c8064da9a25818310) | `License-GPL-3.0.txt` |
| PCSX-ReARMed | PlayStation (performance) | GPL-2.0 | [libretro/pcsx_rearmed @ 921faa09](https://github.com/libretro/pcsx_rearmed/tree/921faa093e588c892d702b96419af2196f3d08dc) | `License-GPL-2.0.txt` |
| SwanStation | PlayStation (quality) | GPL-3.0 | [libretro/swanstation @ 631f0fb3](https://github.com/libretro/swanstation/tree/631f0fb31b809e0f889d7c551fe695788e39c1d3) | `License-GPL-3.0.txt` |
| Mupen64Plus-Next | Nintendo 64 | GPL-2.0 | [libretro/mupen64plus-libretro-nx @ 8623e490](https://github.com/libretro/mupen64plus-libretro-nx/tree/8623e490a8773fcb6c10f424cebbdb0ac44e88ea) | `License-GPL-2.0.txt` |
| mGBA | Game Boy Advance | MPL-2.0 | [libretro/mgba @ 1cf9aba0](https://github.com/libretro/mgba/tree/1cf9aba08f86ce07e855cb255bfc254c56e24cd8) | `License-MPL-2.0.txt` |
| Snes9x | Super Nintendo | Snes9x license (**non-commercial**) | [libretro/snes9x @ 204ea1c0](https://github.com/libretro/snes9x/tree/204ea1c0b851f960cbf223075eb1c25641cb483c) | `License-Snes9x.txt` |
| Genesis Plus GX | Mega Drive / Genesis | Genesis Plus GX license (**non-commercial**) | [libretro/Genesis-Plus-GX @ 51348f65](https://github.com/libretro/Genesis-Plus-GX/tree/51348f65738b0c75f4b8b4488fbc67645e3769af) | `License-GenesisPlusGX.txt` |
| MeloVertex | Nintendo Switch | AGPL-3.0-or-later (earlier code: MeloNX License) | [VertexSelection/MeloVertex @ fcd0dc99](https://github.com/VertexSelection/MeloVertex/tree/fcd0dc995d3c7e104bcd8a2a0f779d91227be324) | `License-MeloVertex.txt`, `License-MeloVertex-ThirdParty.txt`, `License-AGPL-3.0.txt` |

Snes9x and Genesis Plus GX forbid commercial use, and they are scheduled to be replaced (see `docs/FASE2-PLAN.md`, block 2D). Until then they must not ship in a build that is sold, has in-app purchases, a subscription or ads.

## Components shipped with MeloVertex (Switch, Sideload build only)

| Component | License | Notes | Text |
|---|---|---|---|
| Ryujinx (headless, built with NativeAOT) | MIT | Copyright (c) Ryujinx contributors; notice included in MeloVertex's license file | `License-MeloVertex.txt` |
| .NET runtime (NativeAOT) | MIT | Copyright (c) .NET Foundation and Contributors | `License-dotnet-runtime.txt` |
| SDL2 (prebuilt, from the MeloVertex repository) | zlib | The license file that ships with the prebuilt framework | `License-SDL2.txt` |
| Libraries listed by MeloVertex (FFmpeg, libvpx, Atmosphère, OpenAL Soft, ShellLink) | Various | As listed upstream in `distribution/legal/THIRDPARTY.md` | `License-MeloVertex-ThirdParty.txt` |
| BreakpointJIT (prebuilt, from the MeloVertex repository) | **Not stated** | The upstream repository ships no license file for this binary. Do not ship it in the App Store build. | — |

## Libraries

| Component | Used for | License | Source (pinned revision) | Text |
|---|---|---|---|---|
| MoltenVK | Vulkan on Metal (Switch, GameCube, Wii, 3DS) | Apache-2.0 | [KhronosGroup/MoltenVK @ v1.4.2](https://github.com/KhronosGroup/MoltenVK/tree/v1.4.2) | `License-Apache-2.0.txt` |
| rcheevos | Achievement condition engine | MIT | [RetroAchievements/rcheevos @ v12.5.0](https://github.com/RetroAchievements/rcheevos/tree/v12.5.0) | `License-rcheevos.txt` |
| gotd/td | Telegram client (Telegram bridge) | MIT | [gotd/td @ v0.167.3](https://github.com/gotd/td/tree/v0.167.3) | `License-gotd-td.txt` |
| go-faster/errors | Telegram bridge dependency | BSD-3-Clause | [go-faster/errors @ v0.8.0](https://github.com/go-faster/errors/tree/v0.8.0) | `License-go-faster-errors.txt` |
| Go runtime and standard library | Telegram bridge | BSD-3-Clause | [golang/go @ go1.26.0](https://github.com/golang/go/tree/go1.26.0) | `License-Go.txt` |

## Known gaps

- The larger engines (Dolphin, Azahar, PPSSPP, melonDS DS, SwanStation, Mupen64Plus-Next, mGBA) bundle further libraries under permissive licenses (zlib, BSD, MIT and others). Their notices are in each engine's source tree at the linked revision, but they are not yet copied into the app. Fix planned: have each build script collect the engine's license files into its framework so they survive the CI cache.
- The Go module list covers only the direct dependencies of `Modules/TelegramMTProtoBridge/go.mod`. Transitive modules still need to be listed, for example with `go-licenses`.
