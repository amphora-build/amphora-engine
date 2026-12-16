# Lazy upstream source fetchers driven strictly by `pins.json`.
#
# Non-submodule repos use lightweight archive tarballs (`fetchFromGitHub` /
# `fetchFromGitLab`) instead of full git history clones; submodule repos use
# `fetchgit { fetchSubmodules = true; }`.
{ pkgs, pins }:
let
  mkGitSub = spec:
    pkgs.fetchgit {
      url = spec.url;
      rev = spec.rev;
      fetchSubmodules = true;
      hash = spec.hash;
    };

  mkGitHub = owner: repo: spec:
    pkgs.fetchFromGitHub {
      inherit owner repo;
      rev = spec.rev;
      hash = spec.hash;
    };

  mkGitLab = domain: owner: repo: spec:
    pkgs.fetchFromGitLab {
      inherit domain owner repo;
      rev = spec.rev;
      hash = spec.hash;
    };
in
{
  dxvk = mkGitSub pins.common.dxvk;
  vkd3dProton = mkGitSub pins.common.vkd3dProton;
  fossilize = mkGitSub pins.common.fossilize;

  macosWine = mkGitLab "gitlab.winehq.org" "wine" "wine" pins.macos.wine;
  macosFex = mkGitSub pins.macos.fex;
  macosMesa = mkGitLab "gitlab.freedesktop.org" "mesa" "mesa" pins.macos.mesa;

  androidWine = mkGitHub "amphora-build" "proton-wine" pins.android.wine;
  androidFex = mkGitSub pins.android.fex;
  androidWrapper = mkGitHub "amphora-build" "wrapper-bionic" pins.android.wrapper;
}
