#!/usr/bin/env python3
"""Unit tests for ci/nix/prune-r2-cache.py."""

from __future__ import annotations

import datetime
import importlib.util
import subprocess
import sys
import unittest
from pathlib import Path
from unittest import mock

MOD_PATH = Path(__file__).resolve().parent / "prune-r2-cache.py"
SPEC = importlib.util.spec_from_file_location("prune_r2_cache", MOD_PATH)
assert SPEC and SPEC.loader
prune_r2_cache = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = prune_r2_cache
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

    def test_delete_keys_raises_on_partial_errors_and_invalid_json_with_exit_zero(self) -> None:
        partial_err = subprocess.CompletedProcess(
            args=["aws"],
            returncode=0,
            stdout='{"Errors":[{"Key":"a.narinfo","Code":"InternalError","Message":"boom"}]}',
            stderr="",
        )
        with mock.patch.object(prune_r2_cache.subprocess, "run", return_value=partial_err) as run_mock:
            with self.assertRaises(RuntimeError):
                prune_r2_cache.delete_keys("b", "https://ep", ["a.narinfo"])
            cmd = run_mock.call_args[0][0]
            self.assertIn("--output", cmd)
            self.assertIn("json", cmd)

        bad_json = subprocess.CompletedProcess(args=["aws"], returncode=0, stdout="{not-json", stderr="")
        with mock.patch.object(prune_r2_cache.subprocess, "run", return_value=bad_json):
            with self.assertRaises(RuntimeError):
                prune_r2_cache.delete_keys("b", "https://ep", ["a.narinfo"])

        clean = subprocess.CompletedProcess(args=["aws"], returncode=0, stdout="{}", stderr="")
        with mock.patch.object(prune_r2_cache.subprocess, "run", return_value=clean):
            self.assertEqual(prune_r2_cache.delete_keys("b", "https://ep", ["a.narinfo"]), 1)

    def test_load_sibling_root_hashes_fails_closed(self) -> None:
        bad_payloads = [
            None,
            "",
            "{bad-json",
            "[]",
            '{"hashes":"not-a-list"}',
            '{"hashes":[]}',
            '{"hashes":["short"]}',
        ]
        for payload in bad_payloads:
            with self.subTest(payload=payload):
                with mock.patch.object(prune_r2_cache, "get_object_text", return_value=payload):
                    with self.assertRaises(RuntimeError):
                        prune_r2_cache.load_sibling_root_hashes(
                            "b", "https://ep", ["roots/android-arm64.json", "roots/macos-arm64.json"], "roots/android-arm64.json"
                        )

        good = '{"hashes":["' + ("a" * 32) + '"]}'
        with mock.patch.object(prune_r2_cache, "get_object_text", return_value=good):
            res = prune_r2_cache.load_sibling_root_hashes(
                "b", "https://ep", ["roots/android-arm64.json", "roots/macos-arm64.json"], "roots/android-arm64.json"
            )
            self.assertEqual(res, {"a" * 32})

    def test_plan_stale_deletions_skips_unknown_mtime_when_grace_enabled(self) -> None:
        now = datetime.datetime(2026, 12, 16, 12, 0, 0, tzinfo=datetime.timezone.utc)
        objs = [
            ("bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb.narinfo", None),
            ("nar/unknown-mtime.nar.zst", None),
        ]
        ni, nars, skipped = prune_r2_cache.plan_stale_deletions(objs, set(), set(), now, min_age_seconds=3600)
        self.assertEqual(ni, [])
        self.assertEqual(nars, [])
        self.assertEqual(skipped, 2)

        ni0, nars0, skipped0 = prune_r2_cache.plan_stale_deletions(objs, set(), set(), now, min_age_seconds=0)
        self.assertEqual(ni0, ["bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb.narinfo"])
        self.assertEqual(nars0, ["nar/unknown-mtime.nar.zst"])
        self.assertEqual(skipped0, 0)

    def test_main_orders_snapshot_protects_recent_nar_and_aborts_nar_delete_on_narinfo_error(self) -> None:
        now = datetime.datetime.now(datetime.timezone.utc)
        old = now - datetime.timedelta(hours=48)
        recent = now - datetime.timedelta(minutes=5)
        live_h = "a" * 32
        stale_h = "b" * 32
        recent_h = "c" * 32

        objects = [
            (f"{live_h}.narinfo", old),
            ("nar/live.nar.zst", old),
            (f"{stale_h}.narinfo", old),
            ("nar/stale.nar.zst", old),
            (f"{recent_h}.narinfo", recent),
            ("nar/old-shared-by-recent.nar.zst", old),
        ]
        narinfos = {
            f"{live_h}.narinfo": "URL: nar/live.nar.zst\n",
            f"{recent_h}.narinfo": "URL: nar/old-shared-by-recent.nar.zst\n",
        }
        calls: list[str] = []

        def fake_put(*_a, **_kw):
            calls.append("put_root")

        def fake_list_objs(*_a, **_kw):
            calls.append("list_objects")
            return objects

        def fake_list_keys(*_a, **_kw):
            calls.append("list_roots")
            return ["roots/android-arm64.json"]

        def fake_get(_b, _ep, key):
            return narinfos.get(key)

        deleted_batches: list[list[str]] = []

        def fake_del(_b, _ep, keys):
            calls.append(f"delete:{keys[0]}")
            deleted_batches.append(list(keys))
            return len(keys)

        argv = [
            "prune-r2-cache.py",
            "--endpoint",
            "https://ep",
            "--keep-target",
            "android-arm64",
            "--keep-paths",
            f"/nix/store/{live_h}-foo",
        ]
        with mock.patch.object(prune_r2_cache.sys, "argv", argv), \
            mock.patch.object(prune_r2_cache, "resolve_closure_hashes", return_value=[live_h]), \
            mock.patch.object(prune_r2_cache, "put_object_json", side_effect=fake_put), \
            mock.patch.object(prune_r2_cache, "list_all_objects", side_effect=fake_list_objs), \
            mock.patch.object(prune_r2_cache, "list_all_keys", side_effect=fake_list_keys), \
            mock.patch.object(prune_r2_cache, "get_object_text", side_effect=fake_get), \
            mock.patch.object(prune_r2_cache, "delete_keys", side_effect=fake_del):
            rc = prune_r2_cache.main()

        self.assertEqual(rc, 0)
        # Snapshot order: put root -> list bucket -> read roots -> delete narinfos -> delete nars.
        self.assertEqual(
            calls,
            ["put_root", "list_objects", "list_roots", f"delete:{stale_h}.narinfo", "delete:nar/stale.nar.zst"],
        )
        # Old NAR referenced by recent unrooted .narinfo must NOT be deleted.
        self.assertEqual(deleted_batches, [[f"{stale_h}.narinfo"], ["nar/stale.nar.zst"]])

        # If narinfo delete fails partially, stale NARs must never be touched.
        def fail_first(_b, _ep, keys):
            raise RuntimeError("partial error")

        with mock.patch.object(prune_r2_cache.sys, "argv", argv), \
            mock.patch.object(prune_r2_cache, "resolve_closure_hashes", return_value=[live_h]), \
            mock.patch.object(prune_r2_cache, "put_object_json"), \
            mock.patch.object(prune_r2_cache, "list_all_objects", return_value=objects), \
            mock.patch.object(prune_r2_cache, "list_all_keys", return_value=["roots/android-arm64.json"]), \
            mock.patch.object(prune_r2_cache, "get_object_text", side_effect=fake_get), \
            mock.patch.object(prune_r2_cache, "delete_keys", side_effect=fail_first) as del_mock:
            with self.assertRaises(RuntimeError):
                prune_r2_cache.main()
            self.assertEqual(del_mock.call_count, 1)
            self.assertEqual(del_mock.call_args[0][2], [f"{stale_h}.narinfo"])


if __name__ == "__main__":
    unittest.main()
