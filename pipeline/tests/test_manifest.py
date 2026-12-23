import hashlib
import json
import lzma
import tempfile
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path

from torrens_pipeline.compile import compile_bundle
from torrens_pipeline.manifest import build_manifest, bundle_file_name, compress, dumps

ROOT = Path(__file__).resolve().parents[2]
FIXTURE = ROOT / "pipeline" / "fixtures" / "gtfs-mini"
CONTRACT_MANIFEST = ROOT / "Packages" / "TorrensKit" / "Tests" / "Fixtures" / "Resources" / "manifest.json"
NOW = datetime(2027, 1, 4, 3, 30, tzinfo=timezone.utc)


def shape(value):
    """A value with every leaf replaced by its type, to compare structure."""
    return {key: shape(item) for key, item in value.items()} if isinstance(value, dict) else type(value)


class ManifestTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "mini.sqlite"
            cls.stats = compile_bundle(FIXTURE, path)
            cls.bundle = path.read_bytes()
        cls.compressed = compress(cls.bundle)
        cls.manifest = build_manifest(cls.stats, cls.bundle, cls.compressed, NOW)

    def test_values(self):
        self.assertEqual(
            self.manifest,
            {
                "schema_version": 2,
                "feed_version": 9001,
                "valid_from": "2027-01-04",
                "valid_to": "2027-04-30",
                "generated_at": "2027-01-04T03:30:00Z",
                "bundle": {
                    "url": "torrens-9001.sqlite.xz",
                    "bytes": len(self.compressed),
                    "sha256": hashlib.sha256(self.compressed).hexdigest(),
                    "uncompressed_bytes": len(self.bundle),
                    "uncompressed_sha256": hashlib.sha256(self.bundle).hexdigest(),
                },
                "stats": {
                    "trips": 15,
                    "stops": 14,
                    "routes": 4,
                    "patterns": 5,
                    "timings": 6,
                    "links": 8,
                    "shapes": 5,
                    "trips_with_line": 14,
                },
            },
        )

    def test_checksums_are_lowercase_hex(self):
        for key in ("sha256", "uncompressed_sha256"):
            self.assertRegex(self.manifest["bundle"][key], r"^[0-9a-f]{64}$")

    def test_matches_the_contract_manifest(self):
        contract = json.loads(CONTRACT_MANIFEST.read_text())
        ours = {key: value for key, value in self.manifest.items() if key != "stats"}
        self.assertEqual(shape(ours), shape(contract))
        self.assertEqual(list(ours), list(contract))
        self.assertEqual(list(ours["bundle"]), list(contract["bundle"]))
        # Same feed, so everything that does not depend on the SQLite or xz build is equal.
        for key in ("schema_version", "feed_version", "valid_from", "valid_to", "generated_at"):
            self.assertEqual(ours[key], contract[key])
        self.assertEqual(ours["bundle"]["url"], contract["bundle"]["url"])

    def test_generated_at_is_utc(self):
        adelaide_time = NOW.astimezone(timezone(timedelta(hours=10, minutes=30))).replace(microsecond=123456)
        manifest = build_manifest(self.stats, self.bundle, self.compressed, adelaide_time)
        self.assertEqual(manifest["generated_at"], "2027-01-04T03:30:00Z")

    def test_compressed_bundle_is_xz_and_round_trips(self):
        self.assertEqual(self.compressed[:6], b"\xfd7zXZ\x00")
        self.assertEqual(lzma.decompress(self.compressed, format=lzma.FORMAT_XZ), self.bundle)
        self.assertEqual(self.compressed, lzma.compress(self.bundle, format=lzma.FORMAT_XZ))

    def test_dumps_is_json_with_a_trailing_newline(self):
        text = dumps(self.manifest)
        self.assertTrue(text.endswith("}\n"))
        self.assertEqual(json.loads(text), self.manifest)

    def test_bundle_file_name(self):
        self.assertEqual(bundle_file_name(1733), "torrens-1733.sqlite.xz")


if __name__ == "__main__":
    unittest.main()
