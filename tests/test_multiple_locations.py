"""Swift-only synthetic fixtures. Upload eligibility is not native iCloud sync."""
import json
import os
from pathlib import Path
import re
import sqlite3
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
CLI = os.environ.get("JOURNAL_CLI", str(ROOT / "swift/.build/release/journal-cli"))


class Locations(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="journal-location-fixture-")
        self.addCleanup(self.tmp.cleanup)
        self.db = subprocess.check_output(
            [str(ROOT / "tests/make-fixture.sh"), self.tmp.name], text=True
        ).strip()

    def cli(self, *args, ok=True):
        result = subprocess.run([CLI, "--db", self.db, *map(str, args)],
                                capture_output=True, text=True, stdin=subprocess.DEVNULL)
        self.assertEqual(result.returncode == 0, ok, result.stderr)
        return result.stdout

    def sql(self, query, params=()):
        with sqlite3.connect(self.db) as db:
            return db.execute(query, params).fetchall()

    def write(self, *args):
        return int(re.search(r"entry (\d+)", self.cli("write", *args)).group(1))

    def places(self, pk):
        entry = json.loads(self.cli("show", pk, "--json"))
        return [p for asset in entry["assets"] for p in asset.get("places", [])]

    def test_create_append_replace_clear(self):
        pk = self.write("--add-location", "37.8199,-122.4783,Golden Gate Bridge",
                        "--add-location", "47.62,-122.35,Seattle, WA")
        self.assertEqual([p["name"] for p in self.places(pk)], ["Golden Gate Bridge", "Seattle, WA"])
        self.cli("edit", pk, "--add-location", "0,0,Origin")
        self.assertEqual([p["name"] for p in self.places(pk)],
                         ["Golden Gate Bridge", "Seattle, WA", "Origin"])
        self.cli("edit", pk, "--lat", "10", "--lon", "20", "--place", "Replacement")
        self.assertEqual([p["name"] for p in self.places(pk)], ["Replacement"])
        self.cli("edit", pk, "--clear-location")
        self.assertEqual(self.places(pk), [])

    def test_append_keeps_native_identity_and_marks_upload_eligible(self):
        pk = self.write("--body", "Opaque fixture", "--lat", "1", "--lon", "2",
                        "--place", "Original", "--city", "City", "--location-presentation", "large")
        asset = self.sql("select Z_PK,ZID,ZASSETMETADATA from ZJOURNALENTRYASSETMO where ZENTRY=?", (pk,))[0]
        original = json.loads(asset[2][1:])
        original["opaqueNativeProperty"] = {"unknown": [1, "keep"]}
        original["visitsData"][0]["opaqueVisitProperty"] = {"foo": "bar"}
        self.sql("update ZJOURNALENTRYASSETMO set ZASSETMETADATA=?,ZISUPLOADEDTOCLOUD=1,ZRECORDSYSTEMFIELDS=? where Z_PK=?",
                 (b"\x01"+json.dumps(original).encode(), b"synthetic-record", asset[0]))
        self.sql("update ZJOURNALENTRYMO set ZISUPLOADEDTOCLOUD=1,ZMERGEABLEATTRIBUTES=? where Z_PK=?",
                 (b"synthetic-crdt", pk))
        entry_query = "select ZID,ZASSETORDERING,ZTEXT,ZMERGEABLEATTRIBUTES from ZJOURNALENTRYMO where Z_PK=?"
        before = self.sql(entry_query, (pk,))
        self.cli("edit", pk, "--add-location", "3,4,Second")
        after = self.sql("select Z_PK,ZID,ZISSLIM,ZISUPLOADEDTOCLOUD,ZRECORDSYSTEMFIELDS,ZASSETMETADATA from ZJOURNALENTRYASSETMO where ZENTRY=?", (pk,))
        self.assertEqual(len(after), 1)
        self.assertEqual(after[0][:5], (asset[0], asset[1], 0, 0, b"synthetic-record"))
        meta = json.loads(after[0][5][1:])
        self.assertEqual(meta["opaqueNativeProperty"], original["opaqueNativeProperty"])
        self.assertEqual(meta["visitsData"][0], original["visitsData"][0])
        self.assertEqual([p["name"] for p in self.places(pk)], ["Original", "Second"])
        self.assertEqual(self.sql(entry_query, (pk,)), before)
        self.assertEqual(self.sql("select ZISUPLOADEDTOCLOUD from ZJOURNALENTRYMO where Z_PK=?", (pk,)), [(0,)])

    def test_refuses_corrupt_ordering_before_creating_map(self):
        pk = self.write("--body", "Existing fixture")
        valid = "855c717e-507b-42c4-9f16-958ea88cd985"
        other = "c9642779-e01a-4ab8-9edc-c01447dbeeb4"
        blobs = ["[]", b"{", b"{}", b"null", json.dumps([valid]).encode(),
                 json.dumps(["not-uuid", 0]).encode(),
                 json.dumps([valid, True]).encode(),
                 json.dumps([valid, -1]).encode(),
                 json.dumps([valid, 0.5]).encode(),
                 json.dumps([valid, 2**63-1]).encode(),
                 json.dumps([valid, 2**63-2]).encode(),
                 json.dumps([valid, 0, valid.upper(), 1]).encode(),
                 json.dumps([valid, 0, other, 0]).encode()]
        for blob in blobs:
            with self.subTest(blob=blob):
                self.sql("update ZJOURNALENTRYMO set ZASSETORDERING=? where Z_PK=?", (blob, pk))
                before = self.sql("select * from ZJOURNALENTRYMO where Z_PK=?", (pk,))
                for dry in [[], ["--dry-run"]]:
                    self.cli("edit", pk, "--add-location", "1,2,Pin", *dry, ok=False)
                    self.assertEqual(self.sql("select * from ZJOURNALENTRYMO where Z_PK=?", (pk,)), before)
                    self.assertEqual(self.sql("select * from ZJOURNALENTRYASSETMO where ZENTRY=?", (pk,)), [])
        # A genuine, already ordered link is retained while a new map is appended.
        self.sql("update ZJOURNALENTRYMO set ZASSETORDERING=NULL where Z_PK=?", (pk,))
        self.cli("edit", pk, "--add-link", "https://example.com")
        ordering = json.loads(self.sql("select ZASSETORDERING from ZJOURNALENTRYMO where Z_PK=?", (pk,))[0][0])
        self.cli("edit", pk, "--add-location", "1,2,Pin")
        updated = json.loads(self.sql("select ZASSETORDERING from ZJOURNALENTRYMO where Z_PK=?", (pk,))[0][0])
        self.assertEqual(updated[:len(ordering)], ordering)
        self.assertEqual(len(updated), len(ordering)+2)
        self.assertEqual(updated[-1], ordering[-1]+1)

    def test_refuses_invalid_map_identity_and_boolean_coordinates(self):
        pk = self.write("--lat", "1", "--lon", "2")
        asset_pk, asset_id, parent_id, blob = self.sql(
            "select Z_PK,ZID,ZPARENTID,ZASSETMETADATA from ZJOURNALENTRYASSETMO where ZENTRY=?", (pk,)
        )[0]
        bad_meta = json.loads(blob[1:])
        bad_meta["visitsData"][0]["latitude"] = True
        malformed = [
            (b"x", parent_id, blob),
            (asset_id, b"y"*16, blob),
            (asset_id, None, blob),
            (parent_id, parent_id, blob),
            (asset_id, parent_id, b"\x01"+json.dumps(bad_meta).encode()),
        ]
        before = self.sql("select * from ZJOURNALENTRYMO where Z_PK=?", (pk,))
        for identity, parent, meta in malformed:
            self.sql("update ZJOURNALENTRYASSETMO set ZID=?,ZPARENTID=?,ZASSETMETADATA=? where Z_PK=?",
                     (identity, parent, meta, asset_pk))
            snapshot = self.sql("select * from ZJOURNALENTRYASSETMO where ZENTRY=?", (pk,))
            for dry in [[], ["--dry-run"]]:
                self.cli("edit", pk, "--add-location", "3,4,Pin", *dry, ok=False)
                self.assertEqual(self.sql("select * from ZJOURNALENTRYASSETMO where ZENTRY=?", (pk,)), snapshot)
            self.assertEqual(self.sql("select * from ZJOURNALENTRYMO where Z_PK=?", (pk,)), before)

    def test_refuses_duplicate_map_uuid(self):
        pk = self.write("--lat", "1", "--lon", "2")
        other = self.write("--lat", "3", "--lon", "4")
        identity = self.sql("select ZID from ZJOURNALENTRYASSETMO where ZENTRY=?", (pk,))[0][0]
        self.sql("update ZJOURNALENTRYASSETMO set ZID=? where ZENTRY=?", (identity, other))
        before = self.sql("select * from ZJOURNALENTRYMO where Z_PK=?", (pk,))
        assets = self.sql("select * from ZJOURNALENTRYASSETMO where ZENTRY in (?,?) order by Z_PK", (pk, other))
        for dry in [[], ["--dry-run"]]:
            self.cli("edit", pk, "--add-location", "3,4,Pin", *dry, ok=False)
            self.assertEqual(self.sql("select * from ZJOURNALENTRYMO where Z_PK=?", (pk,)), before)
            self.assertEqual(self.sql("select * from ZJOURNALENTRYASSETMO where ZENTRY in (?,?) order by Z_PK", (pk, other)), assets)

    def test_refuses_invalid_or_ambiguous_without_any_change(self):
        pk = self.write("--lat", "1", "--lon", "2")
        before = self.sql("select * from ZJOURNALENTRYMO where Z_PK=?", (pk,))
        assets = self.sql("select * from ZJOURNALENTRYASSETMO where ZENTRY=?", (pk,))
        for options in [
            ["--add-location", "nan,1,x"], ["--add-location", "91,1,x"],
            ["--add-location", "1,181,x"], ["--add-location", "1,2"],
            ["--add-location", "1,2,  "], ["--add-location", "1,2,x", "--clear-location"],
            ["--add-location", "1,2,x", "--lat", "3", "--lon", "4"],
            ["--add-location", "1,2,x", "--place", "ambiguous"],
        ]:
            with self.subTest(options=options):
                self.cli("edit", pk, *options, ok=False)
                self.assertEqual(self.sql("select * from ZJOURNALENTRYMO where Z_PK=?", (pk,)), before)
                self.assertEqual(self.sql("select * from ZJOURNALENTRYASSETMO where ZENTRY=?", (pk,)), assets)
        for blob in [b"\x02unknown-external-ref", b"\x01{", b'\x01{"revision":3,"visitsData":[]}']:
            self.sql("update ZJOURNALENTRYASSETMO set ZASSETMETADATA=? where ZENTRY=?", (blob, pk))
            snapshot = self.sql("select * from ZJOURNALENTRYASSETMO where ZENTRY=?", (pk,))
            for dry in [[], ["--dry-run"]]:
                self.cli("edit", pk, "--add-location", "1,2,x", *dry, ok=False)
                self.assertEqual(self.sql("select * from ZJOURNALENTRYASSETMO where ZENTRY=?", (pk,)), snapshot)
        self.assertEqual(self.sql("select * from ZJOURNALENTRYMO where Z_PK=?", (pk,)), before)


if __name__ == "__main__":
    unittest.main()
