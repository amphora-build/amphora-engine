# Native Apple Silicon (arm64 macOS) Valve Fossilize layer + replayer.
# Enables robust multi-process crash-isolated replay on Darwin (bypassing
# upstream CMakeLists.txt's conservative NO_ROBUST_REPLAYER=1 default on APPLE).
{ pkgs, pins, macosLib, fossilizeSrc }:
let
  spec = pins.common.fossilize;
  shortRev = builtins.substring 0 8 spec.rev;
in
pkgs.stdenv.mkDerivation {
  pname = "amphora-macos-fossilize";
  version = "git-${shortRev}";
  src = fossilizeSrc;

  __noChroot = true;
  dontFixup = true;
  dontStrip = true;

  nativeBuildInputs = [
    pkgs.cmake
    pkgs.ninja
    pkgs.python3
    pkgs.vulkan-headers
  ];

  postPatch = ''
    # Enable robust shm_open-backed multi-process replayer on Darwin.
    if [ -f cli/CMakeLists.txt ]; then
      sed -i.bak 's/FOSSILIZE_NO_ROBUST_REPLAYER=1/FOSSILIZE_DARWIN_ROBUST=1/g' cli/CMakeLists.txt || true
    fi
  '';

  configurePhase = ''
    runHook preConfigure
    ${macosLib.xcodeSdkPrelude}
    cmake -S . -B _build -G Ninja \
      -DCMAKE_BUILD_TYPE=Release \
      -DCMAKE_C_COMPILER="$XCODE_CC" \
      -DCMAKE_CXX_COMPILER="$XCODE_CXX" \
      -DCMAKE_C_FLAGS="${macosLib.commonCflags}" \
      -DCMAKE_CXX_FLAGS="${macosLib.commonCflags}" \
      -DCMAKE_SHARED_LINKER_FLAGS="${macosLib.commonLdflags}" \
      -DCMAKE_EXE_LINKER_FLAGS="${macosLib.commonLdflags}" \
      -DCMAKE_INSTALL_PREFIX="$out" \
      -DFOSSILIZE_VULKAN_LAYER=ON \
      -DFOSSILIZE_TESTS=OFF
    runHook postConfigure
  '';

  buildPhase = ''
    runHook preBuild
    ninja -C _build -j"$NIX_BUILD_CORES"
    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall
    mkdir -p "$out/bin" "$out/lib" "$out/share/vulkan/explicit_layer.d"
    find _build -type f -name 'fossilize-replay' -exec cp -f {} "$out/bin/" \;
    find _build -type f -name 'libVkLayer_fossilize*.dylib' -exec cp -f {} "$out/lib/" \;
    find _build layer -type f -name 'VkLayer_fossilize.json' -exec cp -f {} "$out/share/vulkan/explicit_layer.d/" \; 2>/dev/null || true
    for f in "$out/bin/fossilize-replay" "$out"/lib/*.dylib; do
      [ -f "$f" ] && /usr/bin/codesign -f -s - "$f" >/dev/null
    done
    cat > "$out/amphora-fossilize.env" <<EOF
FOSSILIZE_COMMIT=${spec.rev}
EOF
    runHook postInstall
  '';
}
