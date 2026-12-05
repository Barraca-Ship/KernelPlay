# Núcleos por consola y licencias para App Store comercial

Fecha: 2026-12-05. Análisis técnico, no asesoramiento legal: validarlo con un abogado de propiedad intelectual antes de publicar.

## Referencia: cómo lo hace Manic EMU

- Está en la App Store: gratis con compras dentro de la app ([ficha](https://apps.apple.com/us/app/manic-emu-game-emulator/id6743335790)).
- La app entera es **open source bajo AGPL-3.0** ([repo](https://github.com/Manic-EMU/ManicEMU)).
- Publica los avisos de licencia de cada núcleo en `THIRD_PARTY_NOTICES.md`.
- Usa núcleos GPL: Dolphin, Azahar, Citra, melonDS DS, DeSmuME, PPSSPP, Flycast, Beetle, Mupen64Plus-Next, bsnes, Mesen-S, Nestopia, Gambatte, mGBA, etc.
- También incluye núcleos con licencia **no comercial** (Snes9x, PicoDrive, FBNeo). En una app con compras eso es un riesgo que asume Manic, no un permiso: copiarlo no lo hace legal.

Conclusión: el modelo que funciona es **app open source (GPLv3 o AGPLv3) + App Store + ingresos por compras dentro de la app o suscripción**. La GPL permite cobrar. Lo que no permite es cerrar el código.

## Riesgos que siguen existiendo con ese modelo

- La FSF considera que los términos de la App Store chocan con la GPL. Precedente: VLC retirado en 2011 por la queja de un autor. Hoy hay varios emuladores GPL en la tienda (Manic, Delta), pero cualquier titular de copyright de un núcleo podría pedir la retirada.
- La App Store no da JIT. GameCube, Wii, Switch y 3DS dependen de JIT; en la versión de App Store irán lentos o no funcionarán.
- Switch: riesgo legal alto (Nintendo contra Yuzu en 2024, cierre de Ryujinx) y necesita `prod.keys`. Manic no lo ofrece en la App Store.

## Tabla por consola

Licencias comprobadas en los repos con `gh api repos/<repo>/license` y la cabecera del archivo de licencia.

| Consola | Núcleo actual de KernelPlay | Licencia actual | Alternativa compatible con venta | Licencia |
|---|---|---|---|---|
| Game Boy / Color | — (mGBA) | MPL-2.0 | SameBoy (LIJI32/SameBoy) | MIT/Expat (salvo carpetas iOS y HexFiend) |
| Game Boy Advance | mGBA | MPL-2.0 | mGBA (se mantiene) | MPL-2.0 |
| NES / Famicom | — | — | Nestopia, FCEUmm / Mesen2 | GPL-2.0 / GPL-3.0 |
| SNES | Snes9x | **no comercial** | bsnes (libretro/bsnes), bsnes-jg, Mesen-S | GPL-3.0 |
| Mega Drive / Genesis | Genesis Plus GX | **no comercial** | ClownMDEmu (Clownacy/clownmdemu-libretro) | AGPL-3.0 |
| Master System / Game Gear / SG-1000 | — | — | Gearsystem | GPL-3.0 |
| PlayStation | PCSX-ReARMed, SwanStation | GPL-2.0, GPL-3.0 | Se mantienen; también Beetle PSX | GPL-2.0 |
| Nintendo 64 | Mupen64Plus-Next | GPL-2.0 | Se mantiene; también Gopher64 | GPL-2.0 / GPL-3.0 |
| Nintendo DS | melonDS DS | GPL-3.0 | Se mantiene; también DeSmuME | GPL-2.0 |
| PSP | PPSSPP | GPL-2.0+ | Se mantiene | GPL-2.0+ |
| 3DS | Azahar | GPL | Se mantiene (lento sin JIT) | GPL |
| GameCube / Wii | Dolphin | GPL-2.0+ | Se mantiene (muy lento sin JIT) | GPL-2.0+ |
| Switch | MeloVertex | AGPL-3.0+ | Licencia compatible con app AGPL, pero sin JIT no funciona y riesgo legal alto | AGPL-3.0+ |
| Saturn | — | — | Beetle Saturn, Yabause | GPL-2.0 |
| Dreamcast | — | — | Flycast | GPL-2.0 |
| PC Engine / TurboGrafx | — | — | Beetle PCE | GPL-2.0 |
| WonderSwan | — | — | Beetle WonderSwan | GPL-2.0 |
| Neo Geo Pocket | — | — | Beetle NGP | GPL-2.0 |
| Virtual Boy | — | — | Beetle VB | GPL-2.0 |
| Atari 2600 / 7800 / Jaguar | — | — | Stella / ProSystem / Virtual Jaguar | GPL-2.0 / GPL-2.0 / GPL-3.0 |
| Pokémon Mini | — | — | PokeMini | GPL-3.0+ |
| Arcade | — | — | MAME (libretro/mame) | GPL-2.0+ en conjunto |
| Commodore 64 / Amiga / DOS | — | — | VICE / PUAE / DOSBox Pure | GPL-2.0 |

## Evitar en una app que cobra

| Núcleo | Motivo |
|---|---|
| Snes9x | "Uso no comercial" |
| Genesis Plus GX | "Redistributions may not be sold, nor may they be used in a commercial product" |
| PicoDrive | Misma cláusula que Genesis Plus GX |
| FBNeo | "You may not sell ... or otherwise seek to gain monetary profit"; prohíbe incluso pedir donaciones |
| DuckStation | CC BY-NC-ND 4.0 desde 2024 |

## Qué implica para KernelPlay

1. Publicar el código de KernelPlay bajo GPLv3 o AGPLv3. AGPLv3 es obligatoria si se mantiene MeloVertex o ClownMDEmu.
2. Sustituir Snes9x por bsnes o Mesen-S, y Genesis Plus GX por ClownMDEmu.
3. Incluir en la app el texto completo de cada licencia y un enlace al código exacto, incluidos los parches propios.
4. Cobrar por funciones de la app (suscripción, sincronización en la nube, temas), nunca por juegos ni BIOS.
5. Ocultar en la versión de App Store las consolas que necesitan JIT, o marcarlas como experimentales.
