#!/usr/bin/env python3
"""Push a recipe.json bump straight to amphora-build/amphora main from runtime.env.

Runs at the end of `.github/workflows/build.yml` after a runtime Release is published on
`main`. Commits as the owner of `AMPHORA_PR_TOKEN` (a PAT with contents:write on the target
repo), using their GitHub no-reply address so the commit links to that account, and pushes to
the base branch directly (no PR); a push that loses a race re-clones and retries.
"""

from __future__ import annotations

import argparse
import base64
import datetime
import json
import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import Any

RECIPE_REL_PATH = Path("sdk/src/main/assets/amphora/recipe.json")
RECIPE_ID_RE = re.compile(r"^(?P<ym>\d{4}\.\d{2})-(?P<prefix>m\d+\.)(?P<minor>\d+)$")
SHA256_RE = re.compile(r"^[0-9a-f]{64}$")


def parse_runtime_env(text: str) -> dict[str, str]:
    env: dict[str, str] = {}
    for raw_line in text.splitlines():
        line = raw_line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, val = line.split("=", 1)
        env[key.strip()] = val.strip()
    return env


def next_recipe_id(current_id: str, today: datetime.date | None = None) -> str:
    now = today or datetime.datetime.now(datetime.timezone.utc).date()
    current_ym = f"{now.year:04d}.{now.month:02d}"
    match = RECIPE_ID_RE.match(current_id.strip())
    if not match:
        raise ValueError(f"cannot auto-bump non-standard recipe id: {current_id!r}")
    ym = max(match.group("ym"), current_ym)
    minor = int(match.group("minor")) + 1
    return f"{ym}-{match.group('prefix')}{minor}"


def update_recipe_dict(
    recipe: dict[str, Any],
    env: dict[str, str],
    engine_repo: str = "amphora-build/amphora-engine",
    today: datetime.date | None = None,
) -> tuple[dict[str, Any], bool]:
    required = ("RUNTIME_NAME", "RUNTIME_SHA256", "RUNTIME_SIZE", "RUNTIME_FILES", "RUNTIME_BYTES")
    missing = [k for k in required if not env.get(k)]
    if missing:
        raise ValueError(f"runtime.env missing required keys: {', '.join(missing)}")

    name = env["RUNTIME_NAME"]
    sha = env["RUNTIME_SHA256"].lower()
    if not SHA256_RE.match(sha):
        raise ValueError(f"invalid RUNTIME_SHA256: {sha!r}")
    size = int(env["RUNTIME_SIZE"])
    files = int(env["RUNTIME_FILES"])
    bytes_unpacked = int(env["RUNTIME_BYTES"])
    if size <= 0 or files <= 0 or bytes_unpacked <= 0:
        raise ValueError("RUNTIME_SIZE, RUNTIME_FILES, and RUNTIME_BYTES must be positive integers")

    url = f"https://github.com/{engine_repo}/releases/download/{name}/{name}.tar.xz"
    cur_rt = recipe.get("runtime") or {}
    if (
        cur_rt.get("name") == name
        and str(cur_rt.get("sha256", "")).lower() == sha
        and cur_rt.get("url") == url
        and cur_rt.get("size") == size
        and cur_rt.get("files") == files
        and cur_rt.get("bytes") == bytes_unpacked
    ):
        return recipe, False

    updated = json.loads(json.dumps(recipe))
    updated["id"] = next_recipe_id(str(recipe["id"]), today=today)
    if isinstance(recipe.get("channelSeq"), int) and not isinstance(recipe.get("channelSeq"), bool):
        updated["channelSeq"] = recipe["channelSeq"] + 1
    updated["runtime"] = {
        "name": name,
        "url": url,
        "sha256": sha,
        "size": size,
        "files": files,
        "bytes": bytes_unpacked,
    }
    return updated, True


def format_commit_body(
    old_id: str,
    new_recipe: dict[str, Any],
    env: dict[str, str],
    engine_repo: str,
    engine_sha: str,
    run_id: str,
) -> str:
    rt = new_recipe["runtime"]
    lines = [
        f"Automated runtime recipe bump from {engine_repo} ({engine_sha[:12] or 'manual'}).",
        "",
        f"Recipe ID: {old_id} -> {new_recipe['id']}",
    ]
    if "channelSeq" in new_recipe:
        lines.append(f"Channel Seq: {new_recipe['channelSeq']}")
    lines.extend(
        [
            f"Runtime: {rt['name']}",
            f"SHA-256: {rt['sha256']}",
            f"Archive Size: {rt['size']} B",
            f"Unpacked: {rt['files']} files / {rt['bytes']} B",
        ]
    )
    comp_parts = [
        f"{label} {env[key]}"
        for label, key in (
            ("Wine", "WINE_VERSION"),
            ("FEX", "FEX_VERSION"),
            ("DXVK", "DXVK_VERSION"),
            ("vkd3d-proton", "VKD3D_VERSION"),
            ("Mesa", "MESA_VERSION"),
        )
        if env.get(key)
    ]
    if comp_parts:
        lines.append(f"Components: {', '.join(comp_parts)}")
    if run_id:
        lines.append(f"Engine CI Run: https://github.com/{engine_repo}/actions/runs/{run_id}")
    lines.extend(
        [
            "",
            "Follow-up: verify the CI runtime on device (RunActivity --es install 1 + smoke.sh),",
            "update docs/TRACKING.md, and publish /v1/runtime/android-arm64-bionic/p1.json.",
        ]
    )
    return "\n".join(lines) + "\n"


def _run(cmd: list[str], cwd: Path, env: dict[str, str] | None = None, check: bool = True) -> subprocess.CompletedProcess[str]:
    return subprocess.run(cmd, cwd=str(cwd), env=env, check=check, text=True, capture_output=True)


def git_auth_env(base_env: dict[str, str], token: str) -> dict[str, str]:
    """Return an env dict that passes GitHub auth via GIT_CONFIG extraheader (never URL argv)."""
    sub_env = base_env.copy()
    sub_env["GH_TOKEN"] = token
    sub_env["GIT_TERMINAL_PROMPT"] = "0"
    basic = base64.b64encode(f"x-access-token:{token}".encode("utf-8")).decode("ascii")
    idx = int(sub_env.get("GIT_CONFIG_COUNT", "0") or "0")
    sub_env[f"GIT_CONFIG_KEY_{idx}"] = "http.https://github.com/.extraheader"
    sub_env[f"GIT_CONFIG_VALUE_{idx}"] = f"AUTHORIZATION: basic {basic}"
    sub_env["GIT_CONFIG_COUNT"] = str(idx + 1)
    return sub_env


def commit_identity(user: dict[str, Any]) -> tuple[str, str]:
    """Name and no-reply email of a GitHub account (`/user`), which GitHub links back to it."""
    login = str(user["login"])
    return str(user.get("name") or login), f"{int(user['id'])}+{login}@users.noreply.github.com"


def token_identity(env: dict[str, str]) -> tuple[str, str]:
    """The commit identity of the account that owns the token in `env` (`GH_TOKEN`)."""
    out = _run(["gh", "api", "user"], cwd=Path.cwd(), env=env)
    return commit_identity(json.loads(out.stdout))


def push_recipe_bump(
    env_map: dict[str, str],
    target_repo: str,
    base_branch: str,
    engine_repo: str,
    engine_sha: str,
    run_id: str,
    token: str,
    attempts: int = 3,
    repo_url: str | None = None,
    identity: tuple[str, str] | None = None,
) -> int:
    sub_env = git_auth_env(os.environ, token)
    name, email = identity or token_identity(sub_env)
    url = repo_url or f"https://github.com/{target_repo}.git"

    for attempt in range(1, attempts + 1):
        with tempfile.TemporaryDirectory(prefix="amphora-recipe-") as tmp:
            work = Path(tmp)
            _run(["git", "clone", "--depth", "1", "--branch", base_branch, url, str(work)], cwd=work.parent, env=sub_env)
            _run(["git", "config", "user.name", name], cwd=work, env=sub_env)
            _run(["git", "config", "user.email", email], cwd=work, env=sub_env)

            recipe_path = work / RECIPE_REL_PATH
            old_recipe = json.loads(recipe_path.read_text(encoding="utf-8"))
            new_recipe, changed = update_recipe_dict(old_recipe, env_map, engine_repo=engine_repo)
            if not changed:
                print(f"recipe.json in {target_repo} already pins {env_map['RUNTIME_NAME']}; nothing to push.")
                return 0
            recipe_path.write_text(json.dumps(new_recipe, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")

            sync_script = work / "tools/sync-fixes.py"
            if sync_script.is_file():
                res = _run([sys.executable, str(sync_script), "--check"], cwd=work, env=sub_env, check=False)
                if res.returncode != 0:
                    print(res.stdout, file=sys.stderr)
                    print(res.stderr, file=sys.stderr)
                    raise RuntimeError("tools/sync-fixes.py --check failed after recipe update")

            title = f"recipe {new_recipe['id']}: bump runtime to {new_recipe['runtime']['name']}"
            body = format_commit_body(str(old_recipe["id"]), new_recipe, env_map, engine_repo, engine_sha, run_id)
            _run(["git", "add", str(RECIPE_REL_PATH)], cwd=work, env=sub_env)
            _run(["git", "commit", "-m", title, "-m", body], cwd=work, env=sub_env)
            pushed = _run(["git", "push", "origin", f"HEAD:refs/heads/{base_branch}"], cwd=work, env=sub_env, check=False)
            if pushed.returncode == 0:
                print(f"Pushed to {target_repo}@{base_branch} as {name}: {title}")
                return 0
            if attempt == attempts:
                raise RuntimeError(f"git push to {base_branch} failed: {pushed.stderr.strip()}")
            print(f"Push lost a race on {base_branch} (attempt {attempt}/{attempts}); re-cloning.", file=sys.stderr)
    return 1


def main() -> int:
    parser = argparse.ArgumentParser(description="Push a recipe.json bump to amphora-build/amphora main.")
    parser.add_argument("--runtime-env", type=Path, required=True, help="Path to runtime.env from android-runtime")
    parser.add_argument("--target-repo", default="amphora-build/amphora")
    parser.add_argument("--base-branch", default="main")
    parser.add_argument("--engine-repo", default=os.environ.get("GITHUB_REPOSITORY", "amphora-build/amphora-engine"))
    parser.add_argument("--engine-sha", default=os.environ.get("GITHUB_SHA", ""))
    parser.add_argument("--run-id", default=os.environ.get("GITHUB_RUN_ID", ""))
    parser.add_argument("--dry-run-recipe", type=Path, default=None, help="Local recipe.json path for offline dry-run")
    args = parser.parse_args()

    env_map = parse_runtime_env(args.runtime_env.read_text(encoding="utf-8"))
    if args.dry_run_recipe is not None:
        old_recipe = json.loads(args.dry_run_recipe.read_text(encoding="utf-8"))
        new_recipe, changed = update_recipe_dict(old_recipe, env_map, engine_repo=args.engine_repo)
        print(f"changed={changed} id={old_recipe.get('id')} -> {new_recipe.get('id')} seq={new_recipe.get('channelSeq')}")
        if changed:
            print(format_commit_body(str(old_recipe["id"]), new_recipe, env_map, args.engine_repo, args.engine_sha, args.run_id))
        return 0

    token = os.environ.get("AMPHORA_PR_TOKEN", "").strip()
    if not token:
        print("AMPHORA_PR_TOKEN is not set; skipping automatic recipe push.")
        return 0

    return push_recipe_bump(
        env_map=env_map,
        target_repo=args.target_repo,
        base_branch=args.base_branch,
        engine_repo=args.engine_repo,
        engine_sha=args.engine_sha,
        run_id=args.run_id,
        token=token,
    )


if __name__ == "__main__":
    raise SystemExit(main())
