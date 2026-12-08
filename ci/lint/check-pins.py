#!/usr/bin/env python3
"""Check the values that are written down in more than one place.

BuildStream stages sources without .git, and Wine's configure is driven from
scripts/wine.sh rather than project.conf, so a few facts are necessarily repeated:

- the Wine commit: wine/wine.bst source `ref` == runtime.bst `WINE_COMMIT`
  (the runtime archive name and manifest are built from the latter);
- the FEX commit: fex/fex.bst source `ref` == its `FEX_COMMIT`, and
  `FEX_DESCRIBE` names the same commit (…-g<commit7>, or exactly the tag
  the source tracks);
- the DXVK and vkd3d-proton commits: each element's source `ref` == its
  `DXVK_COMMIT` / `VKD3D_COMMIT` (the runtime's manifest and name are built
  from them), and the version strings written next to them name that commit;
- the Mesa version: mesa/turnip.bst and mesa/lavapipe.bst share the same
  `MESA_VERSION`, tarball URL, and sha256;
- the Android API level: project.conf `target-triple` and the meson cross
  file next to it. Wine (scripts/wine.sh) and the manifest's minSdk
  (scripts/runtime.sh) read `target-triple` through TARGET_TRIPLE.
"""
from __future__ import annotations

import re
import sys
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[2]


def load(rel: str) -> dict:
    return yaml.safe_load((ROOT / rel).read_text(encoding="utf-8"))


def grab(rel: str, pattern: str) -> str:
    m = re.search(pattern, (ROOT / rel).read_text(encoding="utf-8"), re.M)
    if not m:
        raise SystemExit(f"{rel}: no match for {pattern!r}")
    return m.group(1)


def main() -> int:
    errors: list[str] = []

    wine = load("elements/wine/wine.bst")
    runtime = load("elements/runtime.bst")
    git = [s for s in wine["sources"] if s.get("kind") == "git"]
    if len(git) != 1:
        errors.append("wine/wine.bst: expected exactly one git source")
    else:
        ref = git[0]["ref"]
        pinned = runtime["environment"]["WINE_COMMIT"]
        if ref != pinned:
            errors.append(f"Wine commit: wine/wine.bst ref {ref} != runtime.bst WINE_COMMIT {pinned}")

    fex = load("elements/fex/fex.bst")
    fex_git = [s for s in fex["sources"] if s.get("kind") == "git"]
    fex_env = fex["environment"]
    if len(fex_git) != 1:
        errors.append("fex/fex.bst: expected exactly one git source")
    elif fex_git[0]["ref"] != fex_env["FEX_COMMIT"]:
        errors.append(f"FEX commit: fex/fex.bst ref {fex_git[0]['ref']} != FEX_COMMIT {fex_env['FEX_COMMIT']}")
    elif not (
        fex_env["FEX_DESCRIBE"].endswith("-g" + fex_env["FEX_COMMIT"][:7])
        or fex_env["FEX_DESCRIBE"] == fex_git[0].get("track")
    ):
        errors.append(f"FEX_DESCRIBE {fex_env['FEX_DESCRIBE']} is not commit {fex_env['FEX_COMMIT'][:7]}")

    for rel, commit_var, version_vars in (
        ("elements/dxvk/dxvk.bst", "DXVK_COMMIT", ("DXVK_DESCRIBE",)),
        ("elements/vkd3d-proton/vkd3d-proton.bst", "VKD3D_COMMIT", ("VKD3D_BUILD", "VKD3D_DESCRIBE")),
    ):
        element = load(rel)
        env = element["environment"]
        # The first git source is the project; the others are nested submodules.
        ref = next(s["ref"] for s in element["sources"] if s.get("kind") == "git")
        if ref != env[commit_var]:
            errors.append(f"{rel}: ref {ref} != {commit_var} {env[commit_var]}")
        for var in version_vars:
            # `git describe` output: ends in the abbreviated commit, after -g when there is a tag.
            abbrev = env[var].rsplit("-g", 1)[-1]
            if len(abbrev) < 7 or not ref.startswith(abbrev):
                errors.append(f"{rel}: {var} {env[var]} is not commit {ref[:12]}")

    turnip = load("elements/mesa/turnip.bst")
    mesa = turnip["environment"]["MESA_VERSION"]
    turnip_tar = next(s for s in turnip["sources"] if s.get("kind") == "tar")
    if turnip_tar["url"] != f"mesa:mesa-{mesa}.tar.xz":
        errors.append(f"mesa/turnip.bst: source {turnip_tar['url']} is not Mesa {mesa}")

    for rel in ("elements/mesa/lavapipe.bst", "elements/mesa/wgl.bst"):
        other = load(rel)
        other_mesa = other["environment"]["MESA_VERSION"]
        other_tar = next(s for s in other["sources"] if s.get("kind") == "tar")
        if other_tar["url"] != f"mesa:mesa-{other_mesa}.tar.xz":
            errors.append(f"{rel}: source {other_tar['url']} is not Mesa {other_mesa}")
        if other_mesa != mesa or other_tar["ref"] != turnip_tar["ref"]:
            errors.append(
                f"{rel} (Mesa {other_mesa}, {other_tar['ref'][:12]}) != "
                f"mesa/turnip.bst (Mesa {mesa}, {turnip_tar['ref'][:12]})"
            )

    fonts = load("elements/fonts/liberation.bst")
    fonts_ver = str(fonts["environment"]["FONTS_VERSION"])
    fonts_tar = next(s["url"] for s in fonts["sources"] if s.get("kind") == "tar")
    if not fonts_tar.endswith(f"/liberation-fonts-ttf-{fonts_ver}.tar.gz"):
        errors.append(f"fonts/liberation.bst: source {fonts_tar} is not Liberation {fonts_ver}")

    cjk_fonts = load("elements/fonts/noto-cjk.bst")
    cjk_commit = str(cjk_fonts["environment"]["CJK_FONTS_COMMIT"])
    cjk_src = next(s["url"] for s in cjk_fonts["sources"] if s.get("filename") == "NotoSansCJK-Regular.ttc")
    if f"/{cjk_commit}/" not in cjk_src:
        errors.append(f"fonts/noto-cjk.bst: source {cjk_src} does not match CJK_FONTS_COMMIT {cjk_commit}")

    fossilize = load("elements/tools/fossilize.bst")
    fossilize_ref = next(s["ref"] for s in fossilize["sources"] if s.get("kind") == "git")
    fossilize_env = fossilize["environment"]["FOSSILIZE_COMMIT"]
    if fossilize_ref != fossilize_env:
        errors.append(f"tools/fossilize.bst: ref {fossilize_ref} != FOSSILIZE_COMMIT {fossilize_env}")

    wrapper = load("elements/mesa/wrapper.bst")
    wrapper_ref = next(s["ref"] for s in wrapper["sources"] if s.get("kind") == "git")
    wrapper_env = wrapper["environment"]["WRAPPER_COMMIT"]
    if wrapper_ref != wrapper_env:
        errors.append(f"mesa/wrapper.bst: ref {wrapper_ref} != WRAPPER_COMMIT {wrapper_env}")

    # Media stack versions: runtime.bst env must match every GStreamer/FFmpeg element tarball.
    gst_ver = str(runtime["environment"]["GSTREAMER_VERSION"])
    for gst_rel in (
        "elements/libs/gstreamer.bst",
        "elements/libs/gst-plugins-base.bst",
        "elements/libs/gst-plugins-good.bst",
        "elements/libs/gst-plugins-bad.bst",
        "elements/libs/gst-plugins-ugly.bst",
        "elements/libs/gst-libav.bst",
    ):
        gst_el = load(gst_rel)
        gst_tar = next(s["url"] for s in gst_el["sources"] if s.get("kind") == "tar")
        if not gst_tar.endswith(f"-{gst_ver}.tar.xz"):
            errors.append(f"{gst_rel}: source {gst_tar} does not match runtime.bst GSTREAMER_VERSION {gst_ver}")

    ffmpeg_ver = str(runtime["environment"]["FFMPEG_VERSION"])
    ffmpeg_el = load("elements/libs/ffmpeg.bst")
    ffmpeg_tar = next(s["url"] for s in ffmpeg_el["sources"] if s.get("kind") == "tar")
    if ffmpeg_tar != f"ffmpeg:ffmpeg-{ffmpeg_ver}.tar.xz" and not ffmpeg_tar.endswith(f"/ffmpeg-{ffmpeg_ver}.tar.xz"):
        errors.append(f"libs/ffmpeg.bst: source {ffmpeg_tar} does not match runtime.bst FFMPEG_VERSION {ffmpeg_ver}")

    # Wine upstream tag vs wine.bst track branch suffix (e.g. experimental-11.0-20261123b <-> amphora/exp-11.0-20261123b).
    if len(git) == 1:
        wine_tag = str(runtime["environment"]["WINE_UPSTREAM_TAG"])
        wine_track = str(git[0].get("track", ""))
        expected_suffix = wine_tag.removeprefix("experimental-")
        if not wine_track.endswith(expected_suffix):
            errors.append(
                f"Wine tag: runtime.bst WINE_UPSTREAM_TAG {wine_tag} does not match wine/wine.bst track {wine_track}"
            )

    # Snapshot prefix shared between build.yml and ci/cache/pull-ci.sh.
    wf_prefix = grab(".github/workflows/build.yml", r"^\s*SNAPSHOT_PREFIX:\s*(\S+)\s*$")
    pull_prefix = grab("ci/cache/pull-ci.sh", r'key="([A-Za-z0-9_-]+)\$\(')
    if wf_prefix != pull_prefix:
        errors.append(f"Snapshot prefix: build.yml {wf_prefix} != ci/cache/pull-ci.sh {pull_prefix}")

    conf = load("project.conf")
    meson_match = re.search(
        r"meson-aarch64-android(\d+)\.ini", conf["elements"]["meson"]["variables"]["meson-global"]
    )
    if not meson_match:
        errors.append("project.conf: could not parse Android API level from meson-global")
        meson_api = "unknown"
    else:
        meson_api = meson_match.group(1)
    api = {
        "project.conf target-triple": grab("project.conf", r"^\s*target-triple:\s*aarch64-linux-android(\d+)\s*$"),
        "project.conf meson cross file": meson_api,
    }
    if len(set(api.values())) != 1:
        errors.append("Android API levels differ: " + ", ".join(f"{k}={v}" for k, v in api.items()))

    if errors:
        print("\n".join(errors), file=sys.stderr)
        return 1
    print(
        f"pins consistent (Wine {git[0]['ref'][:12]}, FEX {fex_env['FEX_COMMIT'][:7]}, "
        f"Mesa {mesa}, GSt {gst_ver}, FFmpeg {ffmpeg_ver}, API {next(iter(api.values()))})"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
