"""Builds the zip that Lambda runs: index.py and the torrens_realtime package.

    python3 package.py build/function.zip

Standard library only. The same source always gives the same bytes: entries are
sorted and carry a fixed date.
"""

import pathlib
import sys
import zipfile

HERE = pathlib.Path(__file__).resolve().parent
# local.py only serves the function on a developer's machine.
SOURCES = ["index.py", *sorted(f"torrens_realtime/{p.name}" for p in (HERE / "torrens_realtime").glob("*.py") if p.name != "local.py")]


def build(target: pathlib.Path) -> list[str]:
    target.parent.mkdir(parents=True, exist_ok=True)
    with zipfile.ZipFile(target, "w", zipfile.ZIP_DEFLATED) as archive:
        for name in SOURCES:
            entry = zipfile.ZipInfo(name, date_time=(2020, 1, 1, 0, 0, 0))
            entry.compress_type = zipfile.ZIP_DEFLATED
            entry.external_attr = 0o644 << 16  # readable by Lambda's user
            archive.writestr(entry, (HERE / name).read_bytes())
    return SOURCES


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit("usage: python3 package.py <zip file to write>")
    names = build(pathlib.Path(sys.argv[1]))
    print(f"wrote {sys.argv[1]} ({len(names)} files)")
