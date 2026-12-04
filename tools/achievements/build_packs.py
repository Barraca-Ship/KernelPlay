#!/usr/bin/env python3
"""Builds the achievement packs bundled with KernelPlay (`Resources/AchievementPacks/*.kplogros`)
and the community catalog index (`community/achievements/index.json`).

Every pack here is written from scratch for KernelPlay. Memory addresses are public facts about
the games (vanilla RAM layout) and were cross-checked against the MIT-licensed Archipelago
clients (https://github.com/ArchipelagoMW/Archipelago, worlds/smw, worlds/sm, worlds/alttp).
No RetroAchievements set or condition logic is copied.

Trigger syntax is the rcheevos one, over the rcheevos address space of the console.
For SNES that is the WRAM offset: $7E1F2E -> 0x1f2e, $7EF374 -> 0xf374.
  0xH = 8 bits, 0x = 16 bits, 0xM..0xT = bit 0..7 of a byte, `_` = AND.

Run: python tools/achievements/build_packs.py
"""
from __future__ import annotations

import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
PACK_DIR = ROOT / "Resources" / "AchievementPacks"
CATALOG_DIR = ROOT / "community" / "achievements"

SOURCE = (
    "Logros creados para KernelPlay. Direcciones de memoria verificadas con los clientes de "
    "Archipelago (licencia MIT) y los mapas de RAM públicos del juego."
)
LICENSE = "CC0 1.0"

# --- Super Mario World (SNES) ------------------------------------------------------------
# $0100 game mode (0x0E overworld = 14, 0x14 level = 20), $0019 power-up (2 cape, 3 fire),
# $187A riding Yoshi, $0DBE lives - 1, $1F2E events (exits) triggered (96 = all),
# $1F27..$1F2A switch palaces (green, yellow, blue, red), $1F11 overworld submap.
SMW_OVERWORLD = "0xH0100=14"
SMW_LEVEL = "0xH0100=20"

SMW = {
    "id": "kp.snes.super-mario-world",
    "console": "snes",
    "title": "Super Mario World",
    "hashes": ["cdd3c8c37322978ca8669b34bc89c804"],
    "titles": ["Super Mario World", "Super Mario World - Super Mario Bros. 4"],
    "achievements": [
        (1, "Primer paso", "Completa tu primera salida.", 5, "flag.fill",
         f"0xH1f2e>=1_{SMW_OVERWORLD}"),
        (2, "Plumas al viento", "Consigue la capa.", 5, "wind",
         f"0xH0019=2_{SMW_LEVEL}"),
        (3, "Manos ardientes", "Consigue la flor de fuego.", 5, "flame.fill",
         f"0xH0019=3_{SMW_LEVEL}"),
        (4, "Compañero verde", "Monta en Yoshi.", 5, "hare.fill",
         f"0xH187a>=1_{SMW_LEVEL}"),
        (5, "Interruptor amarillo", "Activa el palacio del interruptor amarillo.", 10, "square.fill",
         f"0xH1f28=1_{SMW_OVERWORLD}"),
        (6, "Interruptor verde", "Activa el palacio del interruptor verde.", 10, "square.fill",
         f"0xH1f27=1_{SMW_OVERWORLD}"),
        (7, "Interruptor rojo", "Activa el palacio del interruptor rojo.", 10, "square.fill",
         f"0xH1f2a=1_{SMW_OVERWORLD}"),
        (8, "Interruptor azul", "Activa el palacio del interruptor azul.", 10, "square.fill",
         f"0xH1f29=1_{SMW_OVERWORLD}"),
        (9, "Viajero", "Completa 24 salidas.", 10, "map.fill",
         f"0xH1f2e>=24_{SMW_OVERWORLD}"),
        (10, "Medio mapa", "Completa 48 salidas.", 15, "map.fill",
         f"0xH1f2e>=48_{SMW_OVERWORLD}"),
        (11, "Valle oscuro", "Llega al Valle de Bowser.", 15, "mountain.2.fill",
         f"0xH1f11=4_{SMW_OVERWORLD}"),
        (12, "Camino de estrellas", "Entra en el Mundo Estrella.", 15, "star.fill",
         f"0xH1f11=6_{SMW_OVERWORLD}"),
        (13, "Mundo especial", "Llega al Mundo Especial.", 25, "sparkles",
         f"0xH1f11=5_{SMW_OVERWORLD}"),
        (14, "Vidas de sobra", "Acumula 99 vidas.", 25, "heart.fill",
         "0xH0dbe>=98"),
        (15, "Las 96 salidas", "Completa todas las salidas del juego.", 50, "crown.fill",
         f"0xH1f2e>=96_{SMW_OVERWORLD}"),
    ],
}

# --- Super Metroid (SNES) ----------------------------------------------------------------
# $0998 game state (8 = normal gameplay; also excludes title demos),
# $09A4/$09A5 collected items, $09A8/$09A9 collected beams (bits from Archipelago's
# variaRandomizer Items.py), $D828+area boss bits (bit 0 = area boss).
SM_PLAYING = "0xH0998=8"

SM = {
    "id": "kp.snes.super-metroid",
    "console": "snes",
    "title": "Super Metroid",
    "hashes": ["21f3e98df4780ee1c667b84e57d88675"],
    "titles": ["Super Metroid"],
    "achievements": [
        (1, "Rodar", "Consigue la Morfosfera.", 5, "circle.fill", f"0xO09a4=1_{SM_PLAYING}"),
        (2, "Primeras bombas", "Consigue las Bombas.", 5, "burst.fill", f"0xQ09a5=1_{SM_PLAYING}"),
        (3, "Carga", "Consigue el Rayo de carga.", 5, "bolt.fill", f"0xQ09a9=1_{SM_PLAYING}"),
        (4, "Salto alto", "Consigue las Botas de salto.", 5, "arrow.up", f"0xM09a5=1_{SM_PLAYING}"),
        (5, "Velocista", "Consigue el Acelerador.", 10, "hare.fill", f"0xR09a5=1_{SM_PLAYING}"),
        (6, "Frío", "Consigue el Rayo de hielo.", 10, "snowflake", f"0xN09a8=1_{SM_PLAYING}"),
        (7, "Onda", "Consigue el Rayo de onda.", 10, "waveform", f"0xM09a8=1_{SM_PLAYING}"),
        (8, "Calor", "Consigue el Traje Varia.", 10, "thermometer.sun.fill", f"0xM09a4=1_{SM_PLAYING}"),
        (9, "Enganche", "Consigue el Rayo enganche.", 10, "link", f"0xS09a5=1_{SM_PLAYING}"),
        (10, "Rayos X", "Consigue el Visor de rayos X.", 10, "eye.fill", f"0xT09a5=1_{SM_PLAYING}"),
        (11, "Gravedad cero", "Consigue el Traje de gravedad.", 15, "drop.fill", f"0xR09a4=1_{SM_PLAYING}"),
        (12, "Salto espacial", "Consigue el Salto espacial.", 15, "sparkles", f"0xN09a5=1_{SM_PLAYING}"),
        (13, "Torbellino", "Consigue el Ataque giratorio.", 15, "tornado", f"0xP09a4=1_{SM_PLAYING}"),
        (14, "Plasma", "Consigue el Rayo de plasma.", 15, "bolt.horizontal.fill", f"0xP09a8=1_{SM_PLAYING}"),
        (15, "Kraid", "Derrota a Kraid.", 15, "flag.checkered", f"0xMd829=1_{SM_PLAYING}"),
        (16, "Phantoon", "Derrota a Phantoon.", 15, "flag.checkered", f"0xMd82b=1_{SM_PLAYING}"),
        (17, "Draygon", "Derrota a Draygon.", 15, "flag.checkered", f"0xMd82c=1_{SM_PLAYING}"),
        (18, "Ridley", "Derrota a Ridley.", 20, "flag.checkered", f"0xMd82a=1_{SM_PLAYING}"),
        (19, "Cazador", "Derrota a los cuatro jefes principales.", 50, "crown.fill",
         f"0xMd829=1_0xMd82a=1_0xMd82b=1_0xMd82c=1_{SM_PLAYING}"),
    ],
}

# --- The Legend of Zelda: A Link to the Past (SNES) --------------------------------------
# $0010 game module (7 dungeon, 9 overworld, 0x19 = 25 triforce room), save data mirror at
# $7EF000: $F340 bow, $F342 hookshot, $F354 gloves, $F355 boots, $F356 flippers,
# $F357 moon pearl, $F359 sword, $F36C max health (8 per heart, 0xA0 = 20 hearts),
# $F374 pendants, $F37A crystals (bits from Archipelago's alttp Rom.py).
ALTTP_PLAYING = "0xH0010>=7_0xH0010<=9"

ALTTP = {
    "id": "kp.snes.zelda-a-link-to-the-past",
    "console": "snes",
    "title": "The Legend of Zelda: A Link to the Past",
    "hashes": [],
    "titles": [
        "The Legend of Zelda: A Link to the Past",
        "Legend of Zelda, The - A Link to the Past",
        "Zelda no Densetsu - Kamigami no Triforce",
    ],
    "achievements": [
        (1, "Es peligroso ir solo", "Consigue la primera espada.", 5, "shield.fill", f"0xHf359>=1_{ALTTP_PLAYING}"),
        (2, "Arquero", "Consigue el arco.", 5, "scope", f"0xHf340>=1_{ALTTP_PLAYING}"),
        (3, "A toda velocidad", "Consigue las botas de Pegaso.", 10, "figure.run", f"0xHf355=1_{ALTTP_PLAYING}"),
        (4, "Valor", "Consigue el Colgante del Valor.", 10, "seal.fill", f"0xOf374=1_{ALTTP_PLAYING}"),
        (5, "Tres colgantes", "Consigue los tres colgantes.", 15, "seal.fill", f"0xHf374=7_{ALTTP_PLAYING}"),
        (6, "Espada maestra", "Consigue la Espada Maestra.", 20, "bolt.shield.fill", f"0xHf359>=2_{ALTTP_PLAYING}"),
        (7, "Gancho", "Consigue el gancho.", 10, "link", f"0xHf342=1_{ALTTP_PLAYING}"),
        (8, "Nadador", "Consigue las aletas.", 10, "drop.fill", f"0xHf356=1_{ALTTP_PLAYING}"),
        (9, "Perla lunar", "Consigue la Perla de Luna.", 10, "moon.fill", f"0xHf357=1_{ALTTP_PLAYING}"),
        (10, "Fuerza de titán", "Consigue los guantes de titán.", 15, "hand.raised.fill", f"0xHf354=2_{ALTTP_PLAYING}"),
        (11, "Primer cristal", "Rescata a la primera doncella.", 10, "diamond.fill", f"0xHf37a>=1_{ALTTP_PLAYING}"),
        (12, "Siete cristales", "Consigue los siete cristales.", 30, "diamond.fill", f"0xHf37a=127_{ALTTP_PLAYING}"),
        (13, "Espada dorada", "Consigue la espada dorada.", 25, "sparkles", f"0xHf359>=4_{ALTTP_PLAYING}"),
        (14, "Corazón de héroe", "Llega a 20 corazones.", 25, "heart.fill", f"0xHf36c>=160_{ALTTP_PLAYING}"),
        (15, "La Trifuerza", "Termina el juego.", 50, "triangle.fill", "0xH0010=25"),
    ],
}

PACKS = [SMW, SM, ALTTP]

TRIGGER = re.compile(r"^(?:d?0x[HMNOPQRSTX]?[0-9a-f]+(?:=|!=|>=|<=|>|<)\d+)(?:_d?0x[HMNOPQRSTX]?[0-9a-f]+(?:=|!=|>=|<=|>|<)\d+)*$")


def build(spec: dict) -> dict:
    ids = set()
    achievements = []
    for ident, title, description, points, symbol, trigger in spec["achievements"]:
        if ident in ids:
            sys.exit(f"{spec['id']}: duplicated id {ident}")
        if not TRIGGER.match(trigger):
            sys.exit(f"{spec['id']}/{ident}: bad trigger {trigger}")
        ids.add(ident)
        achievements.append({
            "id": ident,
            "title": title,
            "description": description,
            "points": points,
            "symbol": symbol,
            "trigger": trigger,
        })
    return {
        "format": 1,
        "id": spec["id"],
        "console": spec["console"],
        "title": spec["title"],
        "hashes": spec["hashes"],
        "titles": spec["titles"],
        "author": "KernelPlay",
        "version": 1,
        "source": SOURCE,
        "license": LICENSE,
        "achievements": achievements,
    }


def main() -> None:
    PACK_DIR.mkdir(parents=True, exist_ok=True)
    CATALOG_DIR.mkdir(parents=True, exist_ok=True)
    index = []
    for spec in PACKS:
        pack = build(spec)
        name = pack["id"] + ".kplogros"
        (PACK_DIR / name).write_text(json.dumps(pack, ensure_ascii=False, indent=2, sort_keys=True) + "\n", encoding="utf-8")
        index.append({
            "id": pack["id"],
            "console": pack["console"],
            "title": pack["title"],
            "author": pack["author"],
            "achievements": len(pack["achievements"]),
            "points": sum(a["points"] for a in pack["achievements"]),
            "version": pack["version"],
            "license": pack["license"],
            "file": f"../../Resources/AchievementPacks/{name}",
        })
    (CATALOG_DIR / "index.json").write_text(
        json.dumps({"format": 1, "packs": index}, ensure_ascii=False, indent=2) + "\n", encoding="utf-8"
    )
    print(f"{len(index)} packs, {sum(e['achievements'] for e in index)} achievements")


if __name__ == "__main__":
    main()
