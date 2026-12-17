#!/usr/bin/env bash
# Shared runner-routing & GCP amphora-builder lifecycle helper for Nix CI workflows.
#
# Subcommands:
#   gate             Check event trust (main / same-repo PR / workflow_dispatch) and
#                    explicit runner overrides; emits trusted, need-probe, want-gcp.
#   probe <target>   Run `nix build <target> --dry-run` against the configured R2
#                    substituter and set want-gcp=true only when heavy derivations
#                    actually miss binary cache and must be compiled from scratch.
#   start-gcp        Start the 22-core self-hosted GCP VM `amphora-builder` on demand
#                    and emit runs-on / use-gcp outputs (with safe ubuntu-24.04 fallback).
set -euo pipefail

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
    emit_output "want-gcp=false"
    return 0
  fi

  emit_output "trusted=true"
  case "$runner_input" in
    ubuntu-24.04)
      echo "Runner explicitly set to ubuntu-24.04."
      emit_output "need-probe=false"
      emit_output "want-gcp=false"
      ;;
    amphora-builder)
      echo "Runner explicitly set to amphora-builder."
      emit_output "need-probe=false"
      emit_output "want-gcp=true"
      ;;
    auto|*)
      if [[ "$commit_msg" == *"[gcp]"* ]]; then
        echo "Commit message requested [gcp]."
        emit_output "need-probe=false"
        emit_output "want-gcp=true"
      else
        echo "Trusted $event event with runner=auto; probing Nix cache misses via --dry-run."
        emit_output "need-probe=true"
        emit_output "want-gcp=false"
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
    emit_output "want-gcp=false"
    return 0
  fi

  local heavy
  heavy="$(printf '%s\n' "$to_build" | grep -E -e "$HEAVY_DRV_REGEX" || true)"
  if [ -n "$heavy" ]; then
    echo "Uncached heavy derivation(s) detected; routing to amphora-builder:"
    printf '%s\n' "$heavy"
    emit_output "want-gcp=true"
  else
    echo "Only lightweight packaging derivations need building; using free ubuntu-24.04."
    emit_output "want-gcp=false"
  fi
}

cmd_start_gcp() {
  fallback() {
    emit_output 'runs-on="ubuntu-24.04"'
    emit_output "use-gcp=false"
    exit 0
  }

  if [ -z "${GCP_BUILDER_SA_KEY:-}" ]; then
    echo "::warning::GCP_BUILDER_SA_KEY is not configured; falling back to ubuntu-24.04."
    fallback
  fi

  local key_file="${RUNNER_TEMP:-/tmp}/gcp-builder-sa.json"
  trap 'rm -f "${key_file:-}"' EXIT
  printf '%s' "$GCP_BUILDER_SA_KEY" > "$key_file"
  chmod 600 "$key_file"
  if ! gcloud auth activate-service-account --key-file="$key_file" --quiet; then
    echo "::warning::Failed to authenticate GCP_BUILDER_SA_KEY; falling back to ubuntu-24.04."
    fallback
  fi

  local project="${GCP_BUILDER_PROJECT:?GCP_BUILDER_PROJECT is required}"
  local zone="${GCP_BUILDER_ZONE:?GCP_BUILDER_ZONE is required}"
  local instance="${GCP_BUILDER_INSTANCE:?GCP_BUILDER_INSTANCE is required}"

  local status
  status="$(gcloud compute instances describe "$instance" --project="$project" --zone="$zone" --format='value(status)' || true)"
  echo "$instance status: ${status:-unknown}"

  if [ "$status" = "STOPPING" ]; then
    echo "$instance is currently STOPPING; waiting up to 90s for shutdown to finish..."
    for _ in $(seq 1 9); do
      sleep 10
      status="$(gcloud compute instances describe "$instance" --project="$project" --zone="$zone" --format='value(status)' || true)"
      [ "$status" != "STOPPING" ] && break
    done
  fi

  if [ "$status" = "PROVISIONING" ] || [ "$status" = "STAGING" ]; then
    echo "$instance is already starting ($status); waiting up to 60s for RUNNING..."
    for _ in $(seq 1 6); do
      sleep 10
      status="$(gcloud compute instances describe "$instance" --project="$project" --zone="$zone" --format='value(status)' || true)"
      [ "$status" = "RUNNING" ] && break
    done
  fi

  if [ "$status" != "RUNNING" ]; then
    local started=false
    for attempt in 1 2; do
      if gcloud compute instances start "$instance" --project="$project" --zone="$zone" --quiet; then
        started=true
        break
      fi
      echo "::warning::Start attempt $attempt for $instance failed; retrying in 10s..."
      sleep 10
    done

    if [ "$started" != true ]; then
      echo "::warning::Could not start $instance; falling back to ubuntu-24.04."
      fallback
    fi
    echo "Started $instance (on-demand STANDARD)."
    sleep 15
  fi

  emit_output 'runs-on=["self-hosted","amphora-builder"]'
  emit_output "use-gcp=true"
  echo "Routing build to 22-core self-hosted $instance."
}

case "${1:-}" in
  gate)
    cmd_gate
    ;;
  probe)
    shift
    cmd_probe "$@"
    ;;
  start-gcp)
    cmd_start_gcp
    ;;
  *)
    echo "usage: $0 {gate|probe <flake-target>|start-gcp}" >&2
    exit 2
    ;;
esac
