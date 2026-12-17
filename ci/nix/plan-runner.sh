#!/usr/bin/env bash
# Shared runner-routing helper for Nix CI workflows (free ubuntu-24.04 vs Blacksmith).
#
# Subcommands:
#   gate             Check event trust (main / same-repo PR / workflow_dispatch) and
#                    explicit runner overrides; emits trusted, need-probe, runs-on, use-heavy.
#   probe <target>   Run `nix build <target> --dry-run` against the configured R2
#                    substituter and route to HEAVY_RUNNER only when heavy derivations
#                    actually miss binary cache and must be compiled from scratch.
set -euo pipefail

DEFAULT_HEAVY_RUNNER="${HEAVY_RUNNER:-blacksmith-8vcpu-ubuntu-2404}"
HEAVY_DRV_REGEX='-(amphora-(android-(wine|fex|turnip|wrapper|mesa-wgl|fossilize|llvm|lavapipe)|dxvk|vkd3d-proton)|android-(ffmpeg|gstreamer|gst-plugins-|gst-libav|dav1d|glib|gnutls))'

emit_output() {
  if [ -n "${GITHUB_OUTPUT:-}" ]; then
    printf '%s\n' "$1" >> "$GITHUB_OUTPUT"
  else
    printf '%s\n' "$1"
  fi
}

cmd_gate() {
  local event="${EVENT_NAME:-}"
  local repo="${GH_REPO:-}"
  local pr_head_repo="${PR_HEAD_REPO:-}"
  local runner_input="${RUNNER_INPUT:-auto}"
  local commit_msg="${COMMIT_MSG:-}"

  local trusted=false
  case "$event" in
    push|workflow_dispatch)
      trusted=true
      ;;
    pull_request)
      if [ -n "$repo" ] && [ "$pr_head_repo" = "$repo" ]; then
        trusted=true
      fi
      ;;
  esac

  if [ "$trusted" != true ]; then
    echo "Untrusted or scheduled event ($event, pr_head_repo=${pr_head_repo:-none}); isolating on ubuntu-24.04."
    emit_output "trusted=false"
    emit_output "need-probe=false"
    emit_output 'runs-on="ubuntu-24.04"'
    emit_output "use-heavy=false"
    return 0
  fi

  emit_output "trusted=true"
  case "$runner_input" in
    ubuntu-24.04)
      echo "Runner explicitly set to ubuntu-24.04."
      emit_output "need-probe=false"
      emit_output 'runs-on="ubuntu-24.04"'
      emit_output "use-heavy=false"
      ;;
    blacksmith-8vcpu-ubuntu-2404|blacksmith-16vcpu-ubuntu-2404|blacksmith-32vcpu-ubuntu-2404)
      echo "Runner explicitly set to $runner_input."
      emit_output "need-probe=false"
      emit_output "runs-on=\"$runner_input\""
      emit_output "use-heavy=true"
      ;;
    amphora-builder|blacksmith)
      echo "Runner override ($runner_input) mapped to $DEFAULT_HEAVY_RUNNER."
      emit_output "need-probe=false"
      emit_output "runs-on=\"$DEFAULT_HEAVY_RUNNER\""
      emit_output "use-heavy=true"
      ;;
    auto|*)
      if [[ "$commit_msg" == *"[blacksmith]"* ]] || [[ "$commit_msg" == *"[gcp]"* ]]; then
        echo "Commit message requested heavy runner; routing to $DEFAULT_HEAVY_RUNNER."
        emit_output "need-probe=false"
        emit_output "runs-on=\"$DEFAULT_HEAVY_RUNNER\""
        emit_output "use-heavy=true"
      else
        echo "Trusted $event event with runner=auto; probing Nix cache misses via --dry-run."
        emit_output "need-probe=true"
        emit_output 'runs-on="ubuntu-24.04"'
        emit_output "use-heavy=false"
      fi
      ;;
  esac
}

cmd_probe() {
  local target="${1:?usage: plan-runner.sh probe <flake-target>}"
  local nix_args=(build "$target" --dry-run)
  if [ -n "${NIX_EXTRA_SUBSTITUTER:-}" ]; then
    nix_args+=(--option extra-substituters "$NIX_EXTRA_SUBSTITUTER")
  fi

  echo "Probing uncached derivations for $target..."
  local dry_out
  dry_out="$(nix "${nix_args[@]}" 2>&1)"
  printf '%s\n' "$dry_out"

  local to_build
  to_build="$(printf '%s\n' "$dry_out" | awk '
    /^th(is|ese) .*derivation(s)? will be built:/ { in_built = 1; next }
    in_built && /^[[:space:]]+\/nix\/store\// { print $1; next }
    in_built { in_built = 0 }
  ')"

  if [ -z "$to_build" ]; then
    echo "All derivations for $target are cached (0 to build); using free ubuntu-24.04."
    emit_output 'runs-on="ubuntu-24.04"'
    emit_output "use-heavy=false"
    return 0
  fi

  local heavy
  heavy="$(printf '%s\n' "$to_build" | grep -E -e "$HEAVY_DRV_REGEX" || true)"
  if [ -n "$heavy" ]; then
    echo "Uncached heavy derivation(s) detected; routing to $DEFAULT_HEAVY_RUNNER:"
    printf '%s\n' "$heavy"
    emit_output "runs-on=\"$DEFAULT_HEAVY_RUNNER\""
    emit_output "use-heavy=true"
  else
    echo "Only lightweight packaging derivations need building; using free ubuntu-24.04."
    emit_output 'runs-on="ubuntu-24.04"'
    emit_output "use-heavy=false"
  fi
}

case "${1:-}" in
  gate)
    cmd_gate
    ;;
  probe)
    shift
    cmd_probe "$@"
    ;;
  *)
    echo "usage: $0 {gate|probe <flake-target>}" >&2
    exit 2
    ;;
esac
