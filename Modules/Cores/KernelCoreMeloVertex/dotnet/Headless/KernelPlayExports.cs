// KernelPlay Phase 4D: extra NativeAOT exports for Ryujinx.Headless.SDL2 (MeloVertex).
// Copied into src/Ryujinx.Headless.SDL2/KernelPlay/ by scripts/build_melovertex_ios.sh.
// NativeAOT only exports [UnmanagedCallersOnly] entry points from the root assembly, so the
// stream registration and native path wiring live here instead of in Ryujinx.HLE.

using KernelPlay.MeloVertex;
using Silk.NET.Core.Contexts;
using Silk.NET.Vulkan;
using System;
using System.IO;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Runtime.Loader;

namespace KernelPlay.MeloVertex.Host
{
    public static unsafe class KernelPlayExports
    {
        private static string _coreFrameworksDir;
        private static string _helperBinary;
        private static string _moltenVkBinary;
        private static bool _resolversInstalled;

        /// <summary>Path to the shared MoltenVK binary (KernelPlay.app/Frameworks/MoltenVK.framework/MoltenVK).</summary>
        public static string MoltenVkBinary => _moltenVkBinary;

        [UnmanagedCallersOnly(EntryPoint = "kp_melo_register_stream")]
        public static int RegisterStream(IntPtr pathUtf8, CSStreamVTableNative* vtable)
        {
            try
            {
                string path = Marshal.PtrToStringUTF8(pathUtf8);
                if (vtable == null || !KernelCloudStreams.Register(path, *vtable))
                {
                    return -1;
                }

                return 0;
            }
            catch (Exception e)
            {
                Console.WriteLine($"[KernelMeloVertex] register_stream failed: {e}");
                return -2;
            }
        }

        [UnmanagedCallersOnly(EntryPoint = "kp_melo_unregister_stream")]
        public static int UnregisterStream(IntPtr pathUtf8)
        {
            try
            {
                return KernelCloudStreams.Unregister(Marshal.PtrToStringUTF8(pathUtf8)) ? 0 : -1;
            }
            catch
            {
                return -2;
            }
        }

        /// <summary>
        /// Routes the native imports baked into MeloNX (SDL2, RyujinxHelper, BreakpointJIT, MoltenVK)
        /// to the files shipped inside KernelCoreMeloVertex.framework / KernelPlay.app/Frameworks.
        /// </summary>
        [UnmanagedCallersOnly(EntryPoint = "kp_melo_configure_native_paths")]
        public static int ConfigureNativePaths(IntPtr coreFrameworksDirUtf8, IntPtr helperBinaryUtf8, IntPtr moltenVkBinaryUtf8)
        {
            try
            {
                _coreFrameworksDir = Marshal.PtrToStringUTF8(coreFrameworksDirUtf8);
                _helperBinary = Marshal.PtrToStringUTF8(helperBinaryUtf8);
                _moltenVkBinary = Marshal.PtrToStringUTF8(moltenVkBinaryUtf8);

                if (_resolversInstalled)
                {
                    return 0;
                }

                _resolversInstalled = true;

                Type[] anchors =
                {
                    typeof(KernelPlayExports),
                    typeof(Ryujinx.Audio.Backends.SDL2.SDL2HardwareDeviceDriver),
                    typeof(Ryujinx.HLE.Switch),
                    typeof(Ryujinx.Input.Native.NativeGamepad),
                    typeof(Ryujinx.Memory.DualMappedJitAllocator),
                    typeof(Ryujinx.Graphics.Vulkan.VulkanRenderer),
                    typeof(global::SDL2.SDL),
                };

                foreach (Type anchor in anchors)
                {
                    try
                    {
                        NativeLibrary.SetDllImportResolver(anchor.Assembly, Resolve);
                    }
                    catch (InvalidOperationException)
                    {
                        // A resolver is already set for this assembly (or it is shared with another anchor).
                    }
                }

                AssemblyLoadContext.Default.ResolvingUnmanagedDll += (assembly, name) => Resolve(name, assembly, null);

                return 0;
            }
            catch (Exception e)
            {
                Console.WriteLine($"[KernelMeloVertex] configure_native_paths failed: {e}");
                return -1;
            }
        }

        private static IntPtr Resolve(string name, Assembly assembly, DllImportSearchPath? searchPath)
        {
            string target = MapLibrary(name);
            if (target != null && File.Exists(target) && NativeLibrary.TryLoad(target, out IntPtr handle))
            {
                return handle;
            }

            return IntPtr.Zero;
        }

        private static string MapLibrary(string name)
        {
            if (string.IsNullOrEmpty(name))
            {
                return null;
            }

            string leaf = Path.GetFileName(name);

            if (name.Contains("RyujinxHelper", StringComparison.Ordinal))
            {
                // Implemented by the KernelCoreMeloVertex shim itself (alerts, keyboard, callbacks).
                return _helperBinary;
            }

            if (name.Contains("BreakpointJIT", StringComparison.Ordinal))
            {
                return Path.Combine(_coreFrameworksDir ?? string.Empty, "BreakpointJIT.framework", "BreakpointJIT");
            }

            if (name.Contains("SDL2", StringComparison.Ordinal))
            {
                return Path.Combine(_coreFrameworksDir ?? string.Empty, "SDL2.framework", "SDL2");
            }

            if (leaf.Contains("MoltenVK", StringComparison.OrdinalIgnoreCase) ||
                leaf.Contains("vulkan", StringComparison.OrdinalIgnoreCase))
            {
                return _moltenVkBinary;
            }

            return null;
        }

        /// <summary>
        /// Silk.NET maps Vulkan to "__Internal" on iOS (dlopen(NULL)), which only sees images linked
        /// into the main executable. KernelPlay dlopens MoltenVK per core, so load it explicitly and
        /// mirror Vk.GetApi()'s instance/device proc-addr fallback.
        /// </summary>
        public static Vk GetVulkanApi()
        {
            if (!OperatingSystem.IsIOS() || string.IsNullOrEmpty(_moltenVkBinary) || !File.Exists(_moltenVkBinary))
            {
                return Vk.GetApi();
            }

            var ctx = new MultiNativeContext(new DefaultNativeContext(_moltenVkBinary), null);
            var api = new Vk(ctx);

            ctx.Contexts[1] = new LamdaNativeContext(x =>
            {
                if (x.EndsWith("ProcAddr"))
                {
                    return default;
                }

                nint ptr = api.GetDeviceProcAddr(api.CurrentDevice.GetValueOrDefault(), x);
                if (ptr != default)
                {
                    return ptr;
                }

                return api.GetInstanceProcAddr(api.CurrentInstance.GetValueOrDefault(), x);
            });

            return api;
        }
    }
}
