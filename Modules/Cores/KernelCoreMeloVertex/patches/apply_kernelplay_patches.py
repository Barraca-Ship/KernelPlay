#!/usr/bin/env python3
"""KernelPlay Phase 4D: source patches applied to VertexSelection/MeloVertex before `dotnet publish`.

Usage: apply_kernelplay_patches.py <MeloVertex checkout> <KernelCoreMeloVertex module dir>

Every replacement must match exactly once; any drift in upstream aborts the build instead of
silently producing a core without streaming.
"""

import pathlib
import shutil
import sys


def patch(root: pathlib.Path, rel: str, old: str, new: str, count: int = 1) -> None:
    path = root / rel
    text = path.read_bytes().decode("utf-8-sig")
    if "\r\n" in text:
        old, new = old.replace("\n", "\r\n"), new.replace("\n", "\r\n")
    if new in text and old not in text:
        print(f"[patch] {rel}: already applied")
        return
    found = text.count(old)
    if found != count:
        raise SystemExit(f"[patch] {rel}: expected {count} match(es), found {found} for:\n{old}")
    path.write_bytes(text.replace(old, new).encode("utf-8"))
    print(f"[patch] {rel}: ok ({count})")


def main() -> None:
    if len(sys.argv) != 3:
        raise SystemExit(__doc__)

    src = pathlib.Path(sys.argv[1]) / "src"
    module = pathlib.Path(sys.argv[2])

    # 1. KernelPlay sources.
    hle_dir = src / "Ryujinx.HLE" / "KernelPlay"
    host_dir = src / "Ryujinx.Headless.SDL2" / "KernelPlay"
    hle_dir.mkdir(parents=True, exist_ok=True)
    host_dir.mkdir(parents=True, exist_ok=True)
    shutil.copy2(module / "dotnet" / "HLE" / "KernelCloudStorage.cs", hle_dir / "KernelCloudStorage.cs")
    shutil.copy2(module / "dotnet" / "Headless" / "KernelPlayExports.cs", host_dir / "KernelPlayExports.cs")
    print("[patch] KernelPlay sources copied")

    # 2. ProcessLoader: open kpstream:// paths through CloudCircularStorage (no FileStream).
    loader = "Ryujinx.HLE/Loaders/Processes/ProcessLoader.cs"
    patch(src, loader,
          "            FileStream stream = new(path, FileMode.Open, FileAccess.Read);\n"
          "            Xci xci = new(_device.Configuration.VirtualFileSystem.KeySet, stream.AsStorage());",
          "            IStorage xciStorage = KernelPlay.MeloVertex.KernelCloudStreams.IsVirtual(path)\n"
          "                ? KernelPlay.MeloVertex.KernelCloudStreams.OpenStorage(path)\n"
          "                : new FileStream(path, FileMode.Open, FileAccess.Read).AsStorage();\n"
          "            Xci xci = new(_device.Configuration.VirtualFileSystem.KeySet, xciStorage);")
    patch(src, loader,
          "            FileStream file = new(path, FileMode.Open, FileAccess.Read);\n"
          "            PartitionFileSystem partitionFileSystem = new();\n"
          "            partitionFileSystem.Initialize(file.AsStorage()).ThrowIfFailure();",
          "            IStorage nspStorage = KernelPlay.MeloVertex.KernelCloudStreams.IsVirtual(path)\n"
          "                ? KernelPlay.MeloVertex.KernelCloudStreams.OpenStorage(path)\n"
          "                : new FileStream(path, FileMode.Open, FileAccess.Read).AsStorage();\n"
          "            PartitionFileSystem partitionFileSystem = new();\n"
          "            partitionFileSystem.Initialize(nspStorage).ThrowIfFailure();")
    patch(src, loader,
          "            FileStream file = new(path, FileMode.Open, FileAccess.Read);\n"
          "            Nca nca = new(_device.Configuration.VirtualFileSystem.KeySet, file.AsStorage(false));",
          "            IStorage ncaStorage = KernelPlay.MeloVertex.KernelCloudStreams.IsVirtual(path)\n"
          "                ? KernelPlay.MeloVertex.KernelCloudStreams.OpenStorage(path)\n"
          "                : new FileStream(path, FileMode.Open, FileAccess.Read).AsStorage(false);\n"
          "            Nca nca = new(_device.Configuration.VirtualFileSystem.KeySet, ncaStorage);")

    program = "Ryujinx.Headless.SDL2/Program.cs"
    # 3. LoadApplication: virtual paths do not exist on disk.
    patch(src, program,
          "            else if (File.Exists(path))",
          "            else if (File.Exists(path) || KernelPlay.MeloVertex.KernelCloudStreams.IsVirtual(path))")
    # 4. Data root inside Documents/Saves/switch (saves, keys, installed firmware).
    patch(src, program,
          "            AppDataManager.Initialize(Environment.GetFolderPath(Environment.SpecialFolder.MyDocuments));",
          "            AppDataManager.Initialize(Environment.GetEnvironmentVariable(\"KP_MELO_ROOT\") ?? Environment.GetFolderPath(Environment.SpecialFolder.MyDocuments));")
    # 5. Vulkan through the shared MoltenVK.framework (Silk.NET uses __Internal on iOS).
    patch(src, program,
          "                Vk api = Vk.GetApi();",
          "                Vk api = KernelPlay.MeloVertex.Host.KernelPlayExports.GetVulkanApi();")
    patch(src, "Ryujinx.Headless.SDL2/MoltenVK/MoltenVKWindow.cs",
          "            _vk = Vk.GetApi();",
          "            _vk = KernelPlay.MeloVertex.Host.KernelPlayExports.GetVulkanApi();")
    # 6. MoltenVK private config API may be absent in newer MoltenVK builds: never fatal.
    patch(src, "Ryujinx.Graphics.Vulkan/VulkanRenderer.cs",
          "                MVKInitialization.Initialize();",
          "                try { MVKInitialization.Initialize(); } catch (Exception) { /* KernelPlay: optional MVK config */ }")


if __name__ == "__main__":
    main()
