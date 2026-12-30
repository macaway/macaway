# weaselway's packages for this VM: its patches to the compositors and Mesa come
# from its own overlay, the packages for WSL are replaced.
{
  weaselway,
  wulkan,
  kernel,
}:
final: prev:
let
  inherit (final) lib;
  # Lazy: nothing here uses the packages made from these flakes.
  upstream = import "${weaselway}/nix/overlay.nix" {
    freerdp = null;
    dxgdrm = null;
    wulkan = null;
  } final prev;
in
{
  mutter = upstream.mutter.overrideAttrs (old: {
    patches = old.patches ++ [ ../mutter-background-monitors-changed.patch ];
  });
  inherit (upstream)
    kdePackages
    aquamarine
    hyprland
    weaselway-freerdp
    ;

  # Only the drivers that the VM uses.
  weaselway-mesa-wulkan =
    (upstream.weaselway-mesa-wulkan.override {
      galliumDrivers = [
        "zink"
        "llvmpipe"
      ];
      vulkanDrivers = [ "virtio" ];
    }).overrideAttrs
      (old: {
        patches = old.patches ++ [ ../mesa-zink-modifier-features.patch ];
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
    patches = [ ../wulkan-linux-7.4.patch ];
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
