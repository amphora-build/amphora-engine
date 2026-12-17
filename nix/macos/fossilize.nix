# Native Apple Silicon (arm64 macOS) Valve Fossilize layer + replayer.
# Enables robust multi-process crash-isolated replay on Darwin (bypassing
# upstream CMakeLists.txt's conservative NO_ROBUST_REPLAYER=1 default on APPLE).
{ pkgs, pins, root, macosLib, fossilizeSrc }:
let
  P = import ../lib/path.nix;
  spec = pins.common.fossilize;
  shortRev = builtins.substring 0 8 spec.rev;
  prctlPatch = P.file (root + "/patches/macos/fossilize/0001-macos-prctl-guard.patch");
in
pkgs.stdenvNoCC.mkDerivation {
  pname = "amphora-macos-fossilize";
  version = "git-${shortRev}";
  src = fossilizeSrc;

  __noChroot = true;
  dontFixup = true;
  dontStrip = true;
  dontUseCmakeConfigure = true;
  dontUseNinjaBuild = true;

  patches = [
    prctlPatch
  ];

  nativeBuildInputs = [
    pkgs.cmake
    pkgs.ninja
    pkgs.python3
    pkgs.vulkan-headers
    pkgs.coreutils
    pkgs.findutils
  ];

  configurePhase = ''
    runHook preConfigure
    ${macosLib.xcodeSdkPrelude}
    cmake -S . -B _build -G Ninja \
      -DCMAKE_BUILD_TYPE=Release \
      -DCMAKE_OSX_ARCHITECTURES=arm64 \
      -DCMAKE_OSX_DEPLOYMENT_TARGET="${macosLib.deploymentTarget}" \
      -DCMAKE_C_COMPILER="$XCODE_CC" \
      -DCMAKE_CXX_COMPILER="$XCODE_CXX" \
      -DCMAKE_C_FLAGS="${macosLib.commonCflags}" \
      -DCMAKE_CXX_FLAGS="${macosLib.commonCflags}" \
      -DCMAKE_SHARED_LINKER_FLAGS="${macosLib.commonLdflags}" \
      -DCMAKE_EXE_LINKER_FLAGS="${macosLib.commonLdflags}" \
      -DCMAKE_INSTALL_PREFIX="$out" \
      -DFOSSILIZE_VULKAN_LAYER=ON \
      -DFOSSILIZE_CLI=ON \
      -DFOSSILIZE_TESTS=OFF \
      -DFOSSILIZE_REPLAYER_SPIRV_VAL=OFF
    runHook postConfigure
  '';

  buildPhase = ''
    runHook preBuild
    ninja -C _build -j"$NIX_BUILD_CORES" VkLayer_fossilize fossilize-replay fossilize-merge-db fossilize-list
    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall
    mkdir -p "$out/bin" "$out/lib" "$out/share/vulkan/implicit_layer.d"
    cp -f _build/cli/fossilize-replay _build/cli/fossilize-merge-db _build/cli/fossilize-list "$out/bin/"
    cp -f _build/layer/libVkLayer_fossilize.dylib "$out/lib/"
    for f in "$out"/bin/fossilize-* "$out"/lib/*.dylib; do
      [ -f "$f" ] && /usr/bin/codesign -f -s - "$f" >/dev/null
    done
    cat > "$out/share/vulkan/implicit_layer.d/VkLayer_fossilize.json" <<'EOF'
{
    "file_format_version": "1.0.0",
    "layer": {
        "name": "VK_LAYER_fossilize",
        "type": "GLOBAL",
        "library_path": "../../../lib/libVkLayer_fossilize.dylib",
        "api_version": "1.4.303",
        "implementation_version": "1",
        "description": "Fossilize capture layer",
        "functions": {
            "vkGetInstanceProcAddr": "VK_LAYER_fossilize_GetInstanceProcAddr",
            "vkGetDeviceProcAddr": "VK_LAYER_fossilize_GetDeviceProcAddr"
        },
        "enable_environment": {
            "FOSSILIZE": "1"
        },
        "disable_environment": {
            "DISABLE_FOSSILIZE": "1"
        }
    }
}
EOF
    cat > "$out/amphora-fossilize.env" <<EOF
FOSSILIZE_COMMIT=${spec.rev}
EOF
    runHook postInstall
  '';
}
