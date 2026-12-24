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

    def test_holds_the_functions_the_pipeline_and_its_schema_and_nothing_else(self):
        with zipfile.ZipFile(self.zip_path) as archive:
            names = archive.namelist()

        self.assertEqual(
            names,
            [
                "index.py",
                # The builder's pipeline, where it sits in the repository: it
                # finds the schema two folders above its own file.
                "pipeline/torrens_pipeline/__init__.py",
                "pipeline/torrens_pipeline/__main__.py",
                "pipeline/torrens_pipeline/compile.py",
                "pipeline/torrens_pipeline/fetch.py",
                "pipeline/torrens_pipeline/links.py",
                "pipeline/torrens_pipeline/manifest.py",
                "pipeline/torrens_pipeline/shapes.py",
                "pipeline/torrens_pipeline/validate.py",
                "schema/bundle.sql",
                "torrens_realtime/__init__.py",
                "torrens_realtime/adelaide.py",
                "torrens_realtime/api.py",
                "torrens_realtime/builder.py",
                "torrens_realtime/feeds.py",
                "torrens_realtime/gtfsrt.py",
                "torrens_realtime/history.py",
                "torrens_realtime/hosting.py",
                "torrens_realtime/plaintext.py",
                "torrens_realtime/poller.py",
                "torrens_realtime/recorder.py",
                "torrens_realtime/shapes.py",
                "torrens_realtime/store.py",
                "torrens_realtime/stored.py",
                "torrens_realtime/timetable.py",
                "torrens_realtime/upstream.py",
            ],
        )

    def test_the_entries_are_sorted_and_carry_no_folders_caches_or_tests(self):
        with zipfile.ZipFile(self.zip_path) as archive:
            entries = archive.infolist()

        names = [entry.filename for entry in entries]
        self.assertEqual(names, sorted(names))
        self.assertEqual(len(names), len(set(names)))
        for entry in entries:
            self.assertFalse(entry.is_dir())
            self.assertNotIn("__pycache__", entry.filename)
            self.assertNotIn("tests", entry.filename.split("/"))
            self.assertTrue(entry.filename.endswith(".py") or entry.filename == "schema/bundle.sql", entry.filename)
            self.assertEqual(entry.date_time, (2020, 1, 1, 0, 0, 0))

    def test_every_entry_is_the_file_in_the_repository(self):
        repo = pathlib.Path(package.__file__).resolve().parent.parent
        with zipfile.ZipFile(self.zip_path) as archive:
            for name in archive.namelist():
                # The backend's files sit at the top of the zip; the rest keep their place.
                source = repo / name if name.startswith(("pipeline/", "schema/")) else repo / "backend" / name
                self.assertEqual(archive.read(name), source.read_bytes(), name)

    def test_is_far_below_lambdas_50_mb_upload_limit(self):
        # The pipeline and the schema add about 66 KB of source to the backend's own.
        self.assertLess(self.zip_path.stat().st_size, 250_000)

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

    def test_the_handlers_the_template_names_are_in_the_zip(self):
        code = (
            "import sys; sys.path.insert(0, sys.argv[1]); import index; "
            "print(callable(index.handler) and callable(index.poll) and callable(index.build))"
        )
        result = subprocess.run(
            [sys.executable, "-I", "-c", code, str(self.zip_path)], capture_output=True, text=True, cwd=self.zip_path.parent, timeout=60
        )

        self.assertEqual((result.returncode, result.stdout.strip()), (0, "True"), result.stderr)

    def test_the_pipeline_runs_from_the_unpacked_zip_and_finds_its_schema(self):
        # Lambda unpacks the zip into one folder. The pipeline must import from
        # there alone and find the schema it compiles beside it.
        unpacked = self.zip_path.parent / "task"
        with zipfile.ZipFile(self.zip_path) as archive:
            archive.extractall(unpacked)
        code = "\n".join(
            [
                "import pathlib, sqlite3, sys",
                "root = pathlib.Path(sys.argv[1]).resolve()",
                "sys.path.insert(0, str(root / 'pipeline'))",
                "from torrens_pipeline import __main__, compile, fetch, links, manifest, shapes, validate",
                "modules = (__main__, compile, fetch, links, manifest, shapes, validate)",
                "assert all(pathlib.Path(m.__file__).resolve().is_relative_to(root) for m in modules), 'imported from outside the zip'",
                "assert compile.SCHEMA_PATH == root / 'schema' / 'bundle.sql', compile.SCHEMA_PATH",
                "db = sqlite3.connect(':memory:')",
                "db.executescript(compile.SCHEMA_PATH.read_text(encoding='utf-8'))",
                "print(db.execute(\"SELECT count(*) FROM sqlite_master WHERE type = 'table'\").fetchone()[0] > 0)",
            ]
        )
        result = subprocess.run(
            [sys.executable, "-I", "-c", code, str(unpacked)], capture_output=True, text=True, cwd=self.zip_path.parent, timeout=60
        )

        self.assertEqual((result.returncode, result.stdout.strip()), (0, "True"), result.stderr)


if __name__ == "__main__":
    unittest.main()
