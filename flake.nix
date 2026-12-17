{
  description = "Amphora multi-platform Windows game runtime engine (Apple Silicon macOS + Android ARM64)";

  nixConfig = {
    extra-trusted-public-keys = [
      "amphora-nix-cache-1:K35hitxyHMZN8LsJ4edKLMjM7MrpQOn4Vv8JTBDp6UQ="
    ];
  };

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
  };

  outputs = { self, nixpkgs }:
    let
      pins = builtins.fromJSON (builtins.readFile ./pins.json);
      root = ./.;

      forSystems = systems: f:
        nixpkgs.lib.genAttrs systems (system:
          f {
            inherit system;
            pkgs = import nixpkgs { inherit system; };
          });

      mkCommon = pkgs: llvmMingw: sources: {
        fonts = import ./nix/common/fonts.nix { inherit pkgs pins root; };
        dxvk = import ./nix/common/dxvk.nix {
          inherit pkgs pins root llvmMingw;
          dxvkSrc = sources.dxvk;
        };
        vkd3d-proton = import ./nix/common/vkd3d-proton.nix {
          inherit pkgs pins root llvmMingw;
          vkd3dSrc = sources.vkd3dProton;
        };
      };

      darwinOutputs = forSystems [ "aarch64-darwin" ] ({ pkgs, ... }:
        let
          ccacheLib = import ./nix/lib/ccache.nix { inherit pkgs; };
          macosLib = import ./nix/lib/macos.nix { inherit pkgs pins; };
          sources = import ./nix/sources.nix { inherit pkgs pins; };
          llvmMingw = import ./nix/toolchains/llvm-mingw.nix { inherit pkgs pins; };
          common = mkCommon pkgs llvmMingw sources;

          kosmickrisp = import ./nix/macos/kosmickrisp.nix {
            inherit pkgs pins root macosLib ccacheLib;
            mesaSrc = sources.macosMesa;
          };
          fex = import ./nix/macos/fex.nix {
            inherit pkgs pins root macosLib ccacheLib llvmMingw;
            fexSrc = sources.macosFex;
          };
          wine = import ./nix/macos/wine.nix {
            inherit pkgs pins root macosLib ccacheLib llvmMingw;
            wineSrc = sources.macosWine;
          };
          fossilize = import ./nix/macos/fossilize.nix {
            inherit pkgs pins root macosLib;
            fossilizeSrc = sources.fossilize;
          };
          metalBackends = import ./nix/macos/metal-backends.nix {
            inherit pkgs pins;
          };
          amphoraMac = import ./nix/macos/cli.nix {
            inherit pkgs root;
          };
          runtime = import ./nix/macos/runtime.nix {
            inherit pkgs pins root wine fex kosmickrisp fossilize;
            dxvk = common.dxvk;
            vkd3dProton = common.vkd3d-proton;
            dxmt = metalBackends.dxmt;
            mullion = metalBackends.mullion;
            fonts = common.fonts;
          };
        in
        {
          packages = {
            default = runtime;
            macos-runtime = runtime;
            macos-wine = wine;
            macos-fex = fex;
            macos-kosmickrisp = kosmickrisp;
            macos-fossilize = fossilize;
            macos-dxmt = metalBackends.dxmt;
            macos-mullion = metalBackends.mullion;
            amphora-mac = amphoraMac;
            macos-llvm-mingw = llvmMingw;
            fonts = common.fonts;
            dxvk = common.dxvk;
            vkd3d-proton = common.vkd3d-proton;
          };

          devShells.default = pkgs.mkShell {
            name = "amphora-macos-dev";
            packages = [
              pkgs.meson
              pkgs.ninja
              pkgs.cmake
              pkgs.pkg-config
              pkgs.bison
              pkgs.flex
              pkgs.m4
              pkgs.gnumake
              pkgs.ccache
              pkgs.glslang
              pkgs.python3
              pkgs.shellcheck
              pkgs.awscli2
              pkgs.jq
              pkgs.zstd
              llvmMingw
            ];
            shellHook = ''
              export AMPHORA_ROOT="$PWD"
              export LLVM_MINGW_ROOT="${llvmMingw}"
              export MACOSX_DEPLOYMENT_TARGET="${pins.macos.deploymentTarget}"
              export CCACHE_DIR="/var/cache/ccache/macos/dev"
              echo "Amphora macOS devShell ready (llvm-mingw ${pins.toolchains.llvmMingwMacos.tag}, ccache=$CCACHE_DIR)"
            '';
          };

          checks = {
            pins-lint = pkgs.runCommand "amphora-pins-lint" { nativeBuildInputs = [ pkgs.python3 ]; } ''
              python3 ${root}/ci/nix/check-pins.py ${root}
              touch "$out"
            '';
            scripts-lint = pkgs.runCommand "amphora-scripts-lint" {
              nativeBuildInputs = [ pkgs.python3 pkgs.bash pkgs.shellcheck ];
            } ''
              PYTHONPYCACHEPREFIX="$TMPDIR/pycache" find ${root}/ci/nix ${root}/scripts -name '*.py' -print0 | xargs -0 env PYTHONPYCACHEPREFIX="$TMPDIR/pycache" python3 -m py_compile
              find ${root}/ci/nix ${root}/scripts -name '*.sh' -print0 | xargs -0 -n1 bash -n
              touch "$out"
            '';
          };
        });

      linuxOutputs = forSystems [ "x86_64-linux" ] ({ pkgs, ... }:
        let
          ccacheLib = import ./nix/lib/ccache.nix { inherit pkgs; };
          sources = import ./nix/sources.nix { inherit pkgs pins; };
          androidNdk = import ./nix/toolchains/android-ndk.nix { inherit pkgs pins; };
          llvmMingw = import ./nix/toolchains/llvm-mingw.nix { inherit pkgs pins; };
          androidLib = import ./nix/lib/android.nix { inherit pkgs pins androidNdk; };
          common = mkCommon pkgs llvmMingw sources;
          androidLibs = import ./nix/android/libs.nix { inherit pkgs pins root androidLib androidNdk; };
          android = import ./nix/android/components.nix {
            inherit pkgs pins root androidLib ccacheLib androidNdk llvmMingw androidLibs sources;
            dxvk = common.dxvk;
            vkd3dProton = common.vkd3d-proton;
            fonts = common.fonts;
          };
        in
        {
          packages = {
            default = android.runtime;
            android-runtime = android.runtime;
            android-wine = android.wine;
            android-fex = android.fex;
            android-turnip = android.turnip;
            android-wrapper = android.wrapper;
            android-mesa-wgl = android.mesaWgl;
            android-fossilize = android.fossilize;
            android-llvm = android.llvm;
            android-lavapipe = android.lavapipe;
            android-sysroot = androidLibs.sysroot;
            android-ndk = androidNdk;
            android-llvm-mingw = llvmMingw;
            fonts = common.fonts;
            dxvk = common.dxvk;
            vkd3d-proton = common.vkd3d-proton;
          };

          devShells.default = pkgs.mkShell {
            name = "amphora-android-dev";
            packages = [
              pkgs.meson
              pkgs.ninja
              pkgs.cmake
              pkgs.pkg-config
              pkgs.bison
              pkgs.flex
              pkgs.gnumake
              pkgs.ccache
              pkgs.glslang
              pkgs.python3
              pkgs.shellcheck
              pkgs.awscli2
              pkgs.jq
              pkgs.zstd
              androidNdk
              llvmMingw
            ];
            shellHook = ''
              export ANDROID_NDK_HOME="${androidNdk}"
              export LLVM_MINGW_ROOT="${llvmMingw}"
              export TARGET_TRIPLE="${pins.android.targetTriple}"
              export CCACHE_DIR="/var/cache/ccache/android/dev"
              echo "Amphora Android devShell ready (NDK ${pins.toolchains.androidNdk.version}, llvm-mingw ${pins.toolchains.llvmMingwAndroid.tag})"
            '';
          };

          checks = {
            pins-lint = pkgs.runCommand "amphora-pins-lint" { nativeBuildInputs = [ pkgs.python3 ]; } ''
              python3 ${root}/ci/nix/check-pins.py ${root}
              touch "$out"
            '';
            scripts-lint = pkgs.runCommand "amphora-scripts-lint" {
              nativeBuildInputs = [ pkgs.python3 pkgs.bash pkgs.shellcheck ];
            } ''
              PYTHONPYCACHEPREFIX="$TMPDIR/pycache" find ${root}/ci/nix ${root}/scripts -name '*.py' -print0 | xargs -0 env PYTHONPYCACHEPREFIX="$TMPDIR/pycache" python3 -m py_compile
              find ${root}/ci/nix ${root}/scripts -name '*.sh' -print0 | xargs -0 -n1 bash -n
              touch "$out"
            '';
          };
        });
    in
    {
      packages = {
        aarch64-darwin = darwinOutputs.aarch64-darwin.packages;
        x86_64-linux = linuxOutputs.x86_64-linux.packages;
      };
      devShells = {
        aarch64-darwin = darwinOutputs.aarch64-darwin.devShells;
        x86_64-linux = linuxOutputs.x86_64-linux.devShells;
      };
      checks = {
        aarch64-darwin = darwinOutputs.aarch64-darwin.checks;
        x86_64-linux = linuxOutputs.x86_64-linux.checks;
      };
    };
}
