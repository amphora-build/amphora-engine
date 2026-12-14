"""Unit tests for ci/open-recipe-pr.py."""

from __future__ import annotations

import base64
import datetime
import importlib.util
import json
import os
import pathlib
import subprocess
import tempfile
import unittest

SCRIPT = pathlib.Path(__file__).resolve().parent / "open-recipe-pr.py"
SPEC = importlib.util.spec_from_file_location("open_recipe_pr", SCRIPT)
assert SPEC is not None and SPEC.loader is not None
MOD = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MOD)


class OpenRecipePrTest(unittest.TestCase):
    def _sample_recipe(self) -> dict:
        return {
            "format": 1,
            "id": "2026.12-m3.29",
            "channelSeq": 29,
            "runtime": {
                "name": "amphora-wine-11.0-old",
                "url": "https://github.com/amphora-build/amphora-engine/releases/download/amphora-wine-11.0-old/amphora-wine-11.0-old.tar.xz",
                "sha256": "0" * 64,
                "size": 100,
                "files": 10,
                "bytes": 200,
            },
            "components": ["wine", "fex"],
        }

    def _sample_env(self) -> dict[str, str]:
        return MOD.parse_runtime_env(
            "\n".join(
                [
                    "RUNTIME_NAME=amphora-wine-11.0-new123456789-fex-727948a-gfx-1d91edef",
                    f"RUNTIME_SHA256={'a' * 64}",
                    "RUNTIME_SIZE=87316044",
                    "RUNTIME_FILES=1802",
                    "RUNTIME_BYTES=607224024",
                    "WINE_VERSION=11.0",
                    "MESA_VERSION=26.3.1",
                ]
            )
        )

    def test_next_recipe_id_increments_minor_and_tracks_month(self) -> None:
        self.assertEqual(MOD.next_recipe_id("2026.12-m3.29", datetime.date(2026, 12, 13)), "2026.12-m3.30")
        self.assertEqual(MOD.next_recipe_id("2026.12-m3.29", datetime.date(2027, 1, 2)), "2027.01-m3.30")
        # Never goes backwards if system clock lags recipe prefix
        self.assertEqual(MOD.next_recipe_id("2026.12-m3.29", datetime.date(2026, 11, 1)), "2026.12-m3.30")

    def test_update_recipe_dict_bumps_id_seq_and_runtime(self) -> None:
        old = self._sample_recipe()
        env = self._sample_env()
        updated, changed = MOD.update_recipe_dict(old, env, today=datetime.date(2026, 12, 13))
        self.assertTrue(changed)
        self.assertEqual(updated["id"], "2026.12-m3.30")
        self.assertEqual(updated["channelSeq"], 30)
        self.assertEqual(updated["runtime"]["name"], env["RUNTIME_NAME"])
        self.assertEqual(updated["runtime"]["size"], 87316044)
        self.assertEqual(updated["components"], ["wine", "fex"])

        # Re-applying identical runtime.env is a no-op
        again, changed_again = MOD.update_recipe_dict(updated, env, today=datetime.date(2026, 12, 13))
        self.assertFalse(changed_again)
        self.assertEqual(again["id"], "2026.12-m3.30")

    def test_git_auth_env_uses_extraheader_without_clobbering_existing_config(self) -> None:
        base = {
            "GIT_CONFIG_COUNT": "1",
            "GIT_CONFIG_KEY_0": "core.autocrlf",
            "GIT_CONFIG_VALUE_0": "false",
        }
        out = MOD.git_auth_env(base, "secret-token-value")
        self.assertEqual(out["GH_TOKEN"], "secret-token-value")
        self.assertEqual(out["GIT_TERMINAL_PROMPT"], "0")
        self.assertEqual(out["GIT_CONFIG_COUNT"], "2")
        self.assertEqual(out["GIT_CONFIG_KEY_0"], "core.autocrlf")
        self.assertEqual(out["GIT_CONFIG_KEY_1"], "http.https://github.com/.extraheader")
        expected = base64.b64encode(b"x-access-token:secret-token-value").decode("ascii")
        self.assertEqual(out["GIT_CONFIG_VALUE_1"], f"AUTHORIZATION: basic {expected}")

    def test_commit_identity_uses_the_accounts_noreply_address(self) -> None:
        self.assertEqual(
            MOD.commit_identity({"login": "skywalker512", "id": 12960906, "name": "Skywalker512"}),
            ("Skywalker512", "12960906+skywalker512@users.noreply.github.com"),
        )
        self.assertEqual(
            MOD.commit_identity({"login": "someone", "id": 7, "name": None}),
            ("someone", "7+someone@users.noreply.github.com"),
        )

    def test_push_recipe_bump_commits_to_main_as_the_token_owner_and_is_idempotent(self) -> None:
        with tempfile.TemporaryDirectory(prefix="amphora-push-test-") as tmp:
            root = pathlib.Path(tmp)
            bare = root / "origin.git"
            seed = root / "seed"
            subprocess.run(["git", "init", "--bare", "--initial-branch=main", str(bare)], check=True, capture_output=True)
            subprocess.run(["git", "clone", str(bare), str(seed)], check=True, capture_output=True)
            subprocess.run(["git", "config", "user.name", "test"], cwd=seed, check=True)
            subprocess.run(["git", "config", "user.email", "test@example.com"], cwd=seed, check=True)
            recipe = seed / MOD.RECIPE_REL_PATH
            recipe.parent.mkdir(parents=True)
            recipe.write_text(json.dumps(self._sample_recipe(), indent=2) + "\n", encoding="utf-8")
            subprocess.run(["git", "add", "."], cwd=seed, check=True)
            subprocess.run(["git", "commit", "-m", "base"], cwd=seed, check=True, capture_output=True)
            subprocess.run(["git", "push", "origin", "HEAD:refs/heads/main"], cwd=seed, check=True, capture_output=True)

            identity = ("Skywalker512", "12960906+skywalker512@users.noreply.github.com")
            kwargs = dict(
                env_map=self._sample_env(),
                target_repo="amphora-build/amphora",
                base_branch="main",
                engine_repo="amphora-build/amphora-engine",
                engine_sha="abcdef1234567890",
                run_id="42",
                token="secret-token-value",
                repo_url=f"file://{bare}",
                identity=identity,
            )
            self.assertEqual(MOD.push_recipe_bump(**kwargs), 0)

            def git(*args: str) -> str:
                return subprocess.run(
                    ["git", "--git-dir", str(bare), *args], check=True, text=True, capture_output=True
                ).stdout

            self.assertEqual(git("log", "-1", "--format=%an <%ae>", "main").strip(), f"{identity[0]} <{identity[1]}>")
            self.assertTrue(git("log", "-1", "--format=%s", "main").startswith("recipe 2026.12-m3.30: bump runtime to "))
            pushed = json.loads(git("show", f"main:{MOD.RECIPE_REL_PATH}"))
            self.assertEqual(pushed["runtime"]["name"], self._sample_env()["RUNTIME_NAME"])
            self.assertEqual(git("for-each-ref", "--format=%(refname)", "refs/heads").split(), ["refs/heads/main"])

            # Already pinned: no second commit.
            self.assertEqual(MOD.push_recipe_bump(**kwargs), 0)
            self.assertEqual(git("rev-list", "--count", "main").strip(), "2")


if __name__ == "__main__":
    unittest.main()
