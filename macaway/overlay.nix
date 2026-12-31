# The guest's packages for the session. They come from weaselway.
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
  mutter = withPatches prev.mutter ../patches/weaselway/mutter [ ../patches/mutter-background-monitors-changed.patch ];
  kdePackages = prev.kdePackages.overrideScope (
    kfinal: kprev: { kwin = withPatches kprev.kwin ../patches/weaselway/kwin [ ]; }
  );
  aquamarine = withPatches prev.aquamarine ../patches/weaselway/aquamarine [ ];
  hyprland = withPatches prev.hyprland ../patches/weaselway/hyprland [ ];
  # FFmpeg's backend treats 16-bit PCM as unsigned, which garbles audio both
  # ways. Fixed upstream in 3.34.2.
  macaway-freerdp = withPatches prev.freerdp ../patches/weaselway/freerdp [ ];

  # Fixes to Zink and Venus, and only the drivers that the VM uses.
  macaway-mesa =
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
          ++ lib.filesystem.listFilesRecursive ../patches/weaselway/mesa
          ++ [
            ../patches/mesa-zink-modifier-features.patch
            ../patches/mesa-zink-map-write-keep-contents.patch
            ../patches/mesa-zink-persistent-map-memory.patch
            ../patches/mesa-zink-ordered-copy-barrier.patch
            ../patches/mesa-zink-clear-all-attachments.patch
            ../patches/mesa-st-compressed-layers.patch
            ../patches/mesa-tc-failed-buffer-map.patch
          ];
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
  macawayd = final.stdenv.mkDerivation {
    name = "macawayd";
    src = ../macawayd;
    nativeBuildInputs = [
      final.pkg-config
      final.wayland-scanner
    ];
    buildInputs = [
      final.libdrm
      final.macaway-freerdp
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
  macaway-wulkan = final.stdenv.mkDerivation {
    name = "wulkan";
    src = wulkan;
    nativeBuildInputs = kernel.moduleBuildDependencies;
    # The branch macaway of the fork: builds with Linux 7.4, and runs in this VM.
    patches = [ ../patches/wulkand.patch ];
    buildPhase = ''
      make -C kmod KDIR=${kernel.dev}/lib/modules/${kernel.modDirVersion}/build
      make -C guest
    '';
    installPhase = ''
      install -Dm644 kmod/wulkan.ko $out/lib/wulkan.ko
      install -D guest/wulkand $out/bin/wulkand
    '';
  };

  macaway-scripts = final.writeShellApplication {
    name = "mw-start-session";
    runtimeInputs = [
      final.coreutils
      final.systemd
    ];
    text = builtins.readFile ./mw-start-session.sh;
  };
}
