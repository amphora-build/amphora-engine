#!/usr/bin/env python3
"""Open or update a recipe.json bump PR in amphora-build/amphora from runtime.env.

Intended to run at the end of `.github/workflows/build.yml` after a runtime Release
is published on `main`. Requires `AMPHORA_PR_TOKEN` (PAT or GitHub App token with
contents:write + pull-requests:write on the target repo) unless `--dry-run` is set.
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


def format_pr_body(
    old_id: str,
    new_recipe: dict[str, Any],
    env: dict[str, str],
    engine_repo: str,
    engine_sha: str,
    run_id: str,
) -> str:
    rt = new_recipe["runtime"]
    lines = [
        f"Automated runtime recipe bump from `{engine_repo}` (`{engine_sha[:12] or 'manual'}`).",
        "",
        "| Field | Value |",
        "| --- | --- |",
        f"| Recipe ID | `{old_id}` -> `{new_recipe['id']}` |",
    ]
    if "channelSeq" in new_recipe:
        lines.append(f"| Channel Seq | `{new_recipe['channelSeq']}` |")
    lines.extend(
        [
            f"| Runtime | `{rt['name']}` |",
            f"| SHA-256 | `{rt['sha256']}` |",
            f"| Archive Size | `{rt['size']}` B |",
            f"| Unpacked | `{rt['files']}` files / `{rt['bytes']}` B |",
        ]
    )
    comp_parts = [
        f"{label} `{env[key]}`"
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
        lines.append(f"| Components | {', '.join(comp_parts)} |")
    if run_id:
        lines.append(f"| Engine CI Run | https://github.com/{engine_repo}/actions/runs/{run_id} |")
    lines.extend(
        [
            "",
            "### Verification before merge",
            "- [ ] `android.yml` CI green (`RecipeTest` + `sync-fixes.py --check`)",
            "- [ ] Pure CI runtime verified on device (`RunActivity --es install 1` + `smoke.sh`)",
            "- [ ] Update `docs/TRACKING.md` and publish `/v1/runtime/p1.json` after merge",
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


def push_branch_with_lease(work: Path, branch: str, env: dict[str, str]) -> None:
    """Fetch remote branch tip (if it already exists) so --force-with-lease works on shallow clones."""
    fetch = _run(
        ["git", "fetch", "--depth", "1", "origin", f"refs/heads/{branch}:refs/remotes/origin/{branch}"],
        cwd=work,
        env=env,
        check=False,
    )
    if fetch.returncode == 0:
        lease_arg = f"--force-with-lease=refs/heads/{branch}:refs/remotes/origin/{branch}"
    else:
        lease_arg = f"--force-with-lease=refs/heads/{branch}:"
    _run(["git", "push", lease_arg, "origin", f"HEAD:refs/heads/{branch}"], cwd=work, env=env)


def open_or_update_pr(
    env_map: dict[str, str],
    target_repo: str,
    base_branch: str,
    engine_repo: str,
    engine_sha: str,
    run_id: str,
    token: str,
) -> int:
    sub_env = git_auth_env(os.environ, token)

    with tempfile.TemporaryDirectory(prefix="amphora-recipe-pr-") as tmp:
        work = Path(tmp)
        repo_url = f"https://github.com/{target_repo}.git"
        _run(["git", "clone", "--depth", "1", "--branch", base_branch, repo_url, str(work)], cwd=work.parent, env=sub_env)
        _run(["git", "config", "user.name", "amphora-bot"], cwd=work, env=sub_env)
        _run(["git", "config", "user.email", "amphora-bot@users.noreply.github.com"], cwd=work, env=sub_env)

        recipe_path = work / RECIPE_REL_PATH
        old_recipe = json.loads(recipe_path.read_text(encoding="utf-8"))
        new_recipe, changed = update_recipe_dict(old_recipe, env_map, engine_repo=engine_repo)
        if not changed:
            print(f"recipe.json in {target_repo} already pins {env_map['RUNTIME_NAME']}; skipping PR.")
            return 0

        branch = f"bot/recipe-{new_recipe['runtime']['name']}"
        _run(["git", "checkout", "-B", branch], cwd=work, env=sub_env)
        recipe_path.write_text(json.dumps(new_recipe, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")

        sync_script = work / "tools/sync-fixes.py"
        if sync_script.is_file():
            res = _run([sys.executable, str(sync_script), "--check"], cwd=work, env=sub_env, check=False)
            if res.returncode != 0:
                print(res.stdout, file=sys.stderr)
                print(res.stderr, file=sys.stderr)
                raise RuntimeError("tools/sync-fixes.py --check failed after recipe update")

        title = f"recipe {new_recipe['id']}: bump runtime to {new_recipe['runtime']['name']}"
        body = format_pr_body(str(old_recipe["id"]), new_recipe, env_map, engine_repo, engine_sha, run_id)
        _run(["git", "add", str(RECIPE_REL_PATH)], cwd=work, env=sub_env)
        _run(["git", "commit", "-m", title], cwd=work, env=sub_env)
        push_branch_with_lease(work, branch, sub_env)

        existing = _run(
            ["gh", "pr", "list", "-R", target_repo, "--head", branch, "--state", "open", "--json", "number,url"],
            cwd=work,
            env=sub_env,
        )
        prs = json.loads(existing.stdout or "[]")
        if prs:
            pr_num = str(prs[0]["number"])
            _run(
                ["gh", "pr", "edit", pr_num, "-R", target_repo, "--title", title, "--body", body],
                cwd=work,
                env=sub_env,
            )
            print(f"Updated existing recipe PR #{pr_num}: {prs[0]['url']}")
        else:
            created = _run(
                [
                    "gh",
                    "pr",
                    "create",
                    "-R",
                    target_repo,
                    "--base",
                    base_branch,
                    "--head",
                    branch,
                    "--title",
                    title,
                    "--body",
                    body,
                ],
                cwd=work,
                env=sub_env,
            )
            print(f"Opened recipe PR: {created.stdout.strip()}")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description="Open a recipe.json update PR in amphora-build/amphora.")
    parser.add_argument("--runtime-env", type=Path, required=True, help="Path to runtime.env from runtime.bst")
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
            print(format_pr_body(str(old_recipe["id"]), new_recipe, env_map, args.engine_repo, args.engine_sha, args.run_id))
        return 0

    token = os.environ.get("AMPHORA_PR_TOKEN", "").strip()
    if not token:
        print("AMPHORA_PR_TOKEN is not set; skipping automatic recipe PR.")
        return 0

    return open_or_update_pr(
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
