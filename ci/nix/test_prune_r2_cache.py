#!/usr/bin/env python3
"""Unit tests for ci/nix/prune-r2-cache.py."""

from __future__ import annotations

import datetime
import importlib.util
import subprocess
import unittest
from pathlib import Path
from unittest import mock

MOD_PATH = Path(__file__).resolve().parent / "prune-r2-cache.py"
SPEC = importlib.util.spec_from_file_location("prune_r2_cache", MOD_PATH)
assert SPEC and SPEC.loader
prune_r2_cache = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(prune_r2_cache)


class PruneR2CacheTest(unittest.TestCase):
    def test_grace_window_protects_recent_in_flight_objects_and_orders_narinfo_first(self) -> None:
        now = datetime.datetime(2026, 12, 16, 12, 0, 0, tzinfo=datetime.timezone.utc)
        old = now - datetime.timedelta(hours=3)
        recent = now - datetime.timedelta(minutes=10)

        objs = [
            ("nix-cache-info", old),
            ("roots/android-arm64.json", old),
            ("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.narinfo", old),  # live
            ("nar/live.nar.zst", old),  # live
            ("bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb.narinfo", old),  # stale old
            ("nar/old-stale.nar.zst", old),  # stale old
            ("cccccccccccccccccccccccccccccccc.narinfo", recent),  # in-flight
            ("nar/in-flight.nar.zst", recent),  # in-flight
        ]
        stale_ni, stale_nar, skipped = prune_r2_cache.plan_stale_deletions(
            all_objects=objs,
            live_narinfo_keys={"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.narinfo"},
            live_nar_keys={"nar/live.nar.zst"},
            now=now,
            min_age_seconds=3600,
        )
        self.assertEqual(stale_ni, ["bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb.narinfo"])
        self.assertEqual(stale_nar, ["nar/old-stale.nar.zst"])
        self.assertEqual(skipped, 2)

    def test_get_object_text_returns_none_on_404_and_raises_on_transient_error(self) -> None:
        not_found = subprocess.CompletedProcess(
            args=["aws"],
            returncode=254,
            stdout="",
            stderr="An error occurred (NoSuchKey) when calling the GetObject operation: The specified key does not exist.",
        )
        with mock.patch.object(prune_r2_cache.subprocess, "run", return_value=not_found):
            self.assertIsNone(prune_r2_cache.get_object_text("b", "https://ep", "missing.narinfo"))

        transient = subprocess.CompletedProcess(
            args=["aws"],
            returncode=254,
            stdout="",
            stderr="An error occurred (503) when calling the GetObject operation: Service Unavailable",
        )
        with mock.patch.object(prune_r2_cache.subprocess, "run", return_value=transient):
            with self.assertRaises(RuntimeError):
                prune_r2_cache.get_object_text("b", "https://ep", "roots/macos-arm64.json")


if __name__ == "__main__":
    unittest.main()
