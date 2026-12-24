"""Builds the zip that Lambda runs: index.py, the torrens_realtime package, and
for the builder the timetable pipeline with the schema it compiles.

    python3 package.py build/function.zip

Standard library only. The same source always gives the same bytes: entries are
sorted and carry a fixed date.

The pipeline keeps the place it has in the repository: it finds the schema two
folders above its own file (pipeline/torrens_pipeline/compile.py), so in the
zip the two sit at pipeline/torrens_pipeline/ and schema/bundle.sql.
"""

import pathlib
import sys
import zipfile

HERE = pathlib.Path(__file__).resolve().parent
REPO = HERE.parent


def sources() -> dict[str, pathlib.Path]:
    """Every entry of the zip, in order: its name there and the file it is read
    from. Only .py files and the schema travel; glob("*.py") does not descend,
    so no __pycache__ and no tests."""
    files = {"index.py": HERE / "index.py", "schema/bundle.sql": REPO / "schema" / "bundle.sql"}
    # local.py only serves the function on a developer's machine.
    files |= {f"torrens_realtime/{path.name}": path for path in (HERE / "torrens_realtime").glob("*.py") if path.name != "local.py"}
    files |= {f"pipeline/torrens_pipeline/{path.name}": path for path in (REPO / "pipeline" / "torrens_pipeline").glob("*.py")}
    return dict(sorted(files.items()))


def build(target: pathlib.Path) -> list[str]:
    files = sources()
    target.parent.mkdir(parents=True, exist_ok=True)
    with zipfile.ZipFile(target, "w", zipfile.ZIP_DEFLATED) as archive:
        for name, path in files.items():
            entry = zipfile.ZipInfo(name, date_time=(2020, 1, 1, 0, 0, 0))
            entry.compress_type = zipfile.ZIP_DEFLATED
            entry.external_attr = 0o644 << 16  # readable by Lambda's user
            archive.writestr(entry, path.read_bytes())
    return list(files)


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit("usage: python3 package.py <zip file to write>")
    names = build(pathlib.Path(sys.argv[1]))
    print(f"wrote {sys.argv[1]} ({len(names)} files)")
