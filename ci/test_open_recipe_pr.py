"""Unit tests for ci/open-recipe-pr.py."""

from __future__ import annotations

import datetime
import importlib.util
import pathlib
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


if __name__ == "__main__":
    unittest.main()
