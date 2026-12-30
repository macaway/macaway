# weaselway's packages for this VM, without those for WSL.
{
  wulkan,
  kernel,
}:
final: prev:
let
  inherit (final) lib;
  # Copies of weaselway's patches, for the versions in nixpkgs: mutter follows
  # the viewer's resizes, KWin reports its damage, aquamarine and Hyprland follow
  # mode changes, and KWin and Hyprland send no frame when only the cursor moved.
  withPatches =
    package: dir: more:
    package.overrideAttrs (old: {
      patches = (old.patches or [ ]) ++ lib.filesystem.listFilesRecursive dir ++ more;
    });
in
{
  mutter = withPatches prev.mutter ./patches/mutter [ ../patches/mutter-background-monitors-changed.patch ];
  kdePackages = prev.kdePackages.overrideScope (
    kfinal: kprev: { kwin = withPatches kprev.kwin ./patches/kwin [ ]; }
  );
  aquamarine = withPatches prev.aquamarine ./patches/aquamarine [ ];
  hyprland = withPatches prev.hyprland ./patches/hyprland [ ];
  # FFmpeg's backend treats 16-bit PCM as unsigned, which garbles audio both
  # ways. Fixed upstream in 3.34.2.
  weaselway-freerdp = withPatches prev.freerdp ./patches/freerdp [ ];

  # Fixes to Zink and Venus, and only the drivers that the VM uses.
  weaselway-mesa-wulkan =
    (prev.mesa.override {
      galliumDrivers = [
        "zink"
        "llvmpipe"
      ];
      vulkanDrivers = [ "virtio" ];
    }).overrideAttrs
      (old: {
        patches =
          old.patches
          ++ lib.filesystem.listFilesRecursive ./patches/mesa
          ++ [ ../patches/mesa-zink-modifier-features.patch ];
        # For drivers that are not built.
        mesonFlags = old.mesonFlags ++ [
          (lib.mesonEnable "gallium-va" false)
          (lib.mesonEnable "intel-rt" false)
          (lib.mesonBool "teflon" false)
          (lib.mesonOption "tools" "")
        ];
      });

  # Tells the viewer on the host which texture is on the display, and passes
  # its input, clipboard and sound on.
  weaselwayd = final.stdenv.mkDerivation {
    name = "weaselwayd";
    src = ../weaselwayd;
    nativeBuildInputs = [
      final.pkg-config
      final.wayland-scanner
    ];
    buildInputs = [
      final.libdrm
      final.weaselway-freerdp
      final.glib
      final.libpng
      final.wayland
      final.wayland-protocols
    ];
    enableParallelBuilding = true;
    doCheck = true;
    checkTarget = "check";
    nativeCheckInputs = [ final.libdisplay-info ];
    makeFlags = [
      "WULKAN_INCLUDE=${wulkan}/proto"
      "PREFIX=${placeholder "out"}"
    ];
  };

  # wulkan.ko for the flake's kernel, and its daemon.
  weaselway-wulkan = final.stdenv.mkDerivation {
    name = "wulkan";
    src = wulkan;
    nativeBuildInputs = kernel.moduleBuildDependencies;
    # Upstream builds against WSL's older kernels. Linux 7.4 renamed parts of DRM.
    patches = [ ../patches/wulkan-linux-7.4.patch ];
    buildPhase = ''
      make -C kmod KDIR=${kernel.dev}/lib/modules/${kernel.modDirVersion}/build
      make -C guest
    '';
    installPhase = ''
      install -Dm644 kmod/wulkan.ko $out/lib/wulkan.ko
      install -D guest/wulkand $out/bin/wulkand
    '';
  };

  weaselway-scripts = final.writeShellApplication {
    name = "ww-start-session";
    runtimeInputs = [
      final.coreutils
      final.systemd
    ];
    text = builtins.readFile ./ww-start-session.sh;
  };
}
