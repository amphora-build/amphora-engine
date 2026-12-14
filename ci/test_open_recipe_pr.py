"""Unit tests for ci/open-recipe-pr.py."""

from __future__ import annotations

import base64
import datetime
import importlib.util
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

    def test_push_branch_with_lease_creates_and_updates_branch_on_shallow_clone(self) -> None:
        with tempfile.TemporaryDirectory(prefix="amphora-lease-test-") as tmp:
            root = pathlib.Path(tmp)
            bare = root / "origin.git"
            seed = root / "seed"
            subprocess.run(["git", "init", "--bare", "--initial-branch=main", str(bare)], check=True, capture_output=True)
            subprocess.run(["git", "clone", str(bare), str(seed)], check=True, capture_output=True)
            subprocess.run(["git", "config", "user.name", "test"], cwd=seed, check=True)
            subprocess.run(["git", "config", "user.email", "test@example.com"], cwd=seed, check=True)
            (seed / "f.txt").write_text("base\n", encoding="utf-8")
            subprocess.run(["git", "add", "f.txt"], cwd=seed, check=True)
            subprocess.run(["git", "commit", "-m", "base"], cwd=seed, check=True)
            subprocess.run(["git", "push", "origin", "HEAD:refs/heads/main"], cwd=seed, check=True, capture_output=True)

            env = os.environ.copy()
            # 1. Fresh shallow clone pushes brand-new bot branch
            clone1 = root / "clone1"
            subprocess.run(
                ["git", "clone", "--depth", "1", "--branch", "main", f"file://{bare}", str(clone1)],
                check=True,
                capture_output=True,
            )
            subprocess.run(["git", "config", "user.name", "test"], cwd=clone1, check=True)
            subprocess.run(["git", "config", "user.email", "test@example.com"], cwd=clone1, check=True)
            subprocess.run(["git", "checkout", "-B", "bot/recipe-test"], cwd=clone1, check=True, capture_output=True)
            (clone1 / "f.txt").write_text("v1\n", encoding="utf-8")
            subprocess.run(["git", "commit", "-am", "v1"], cwd=clone1, check=True, capture_output=True)
            MOD.push_branch_with_lease(clone1, "bot/recipe-test", env)

            # 2. Second fresh shallow clone updates existing bot branch without stale-info failure
            clone2 = root / "clone2"
            subprocess.run(
                ["git", "clone", "--depth", "1", "--branch", "main", f"file://{bare}", str(clone2)],
                check=True,
                capture_output=True,
            )
            subprocess.run(["git", "config", "user.name", "test"], cwd=clone2, check=True)
            subprocess.run(["git", "config", "user.email", "test@example.com"], cwd=clone2, check=True)
            subprocess.run(["git", "checkout", "-B", "bot/recipe-test"], cwd=clone2, check=True, capture_output=True)
            (clone2 / "f.txt").write_text("v2\n", encoding="utf-8")
            subprocess.run(["git", "commit", "-am", "v2"], cwd=clone2, check=True, capture_output=True)
            MOD.push_branch_with_lease(clone2, "bot/recipe-test", env)

            tip = subprocess.run(
                ["git", "--git-dir", str(bare), "show", "refs/heads/bot/recipe-test:f.txt"],
                check=True,
                text=True,
                capture_output=True,
            ).stdout
            self.assertEqual(tip, "v2\n")


if __name__ == "__main__":
    unittest.main()
