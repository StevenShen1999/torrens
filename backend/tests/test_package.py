import pathlib
import subprocess
import sys
import tempfile
import unittest
import zipfile

import package


class PackageTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.zip_path = pathlib.Path(folder.name) / "out" / "function.zip"
        package.build(self.zip_path)

    def test_holds_the_function_and_nothing_else(self):
        with zipfile.ZipFile(self.zip_path) as archive:
            names = archive.namelist()

        self.assertEqual(
            names,
            [
                "index.py",
                "torrens_realtime/__init__.py",
                "torrens_realtime/adelaide.py",
                "torrens_realtime/api.py",
                "torrens_realtime/feeds.py",
                "torrens_realtime/gtfsrt.py",
                "torrens_realtime/history.py",
                "torrens_realtime/plaintext.py",
                "torrens_realtime/poller.py",
                "torrens_realtime/publisher.py",
                "torrens_realtime/recorder.py",
                "torrens_realtime/shapes.py",
                "torrens_realtime/store.py",
                "torrens_realtime/stored.py",
                "torrens_realtime/timetable.py",
                "torrens_realtime/upstream.py",
            ],
        )

    def test_is_far_below_lambdas_50_mb_upload_limit(self):
        self.assertLess(self.zip_path.stat().st_size, 100_000)

    def test_the_same_source_gives_the_same_bytes(self):
        again = self.zip_path.with_name("again.zip")
        package.build(again)

        self.assertEqual(again.read_bytes(), self.zip_path.read_bytes())

    def test_the_zip_alone_is_enough_to_import_the_handler(self):
        # -I: no environment variables and no current directory on the path, so
        # the import can only be satisfied from inside the zip.
        code = (
            "import sys; sys.path.insert(0, sys.argv[1]); import index; "
            "print(callable(index.handler) and callable(index.poll) and 'boto3' not in sys.modules)"
        )
        result = subprocess.run(
            [sys.executable, "-I", "-c", code, str(self.zip_path)],
            capture_output=True,
            text=True,
            cwd=self.zip_path.parent,
            timeout=60,
        )

        self.assertEqual((result.returncode, result.stdout.strip()), (0, "True"), result.stderr)


if __name__ == "__main__":
    unittest.main()
