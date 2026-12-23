"""Print the reference planner's journeys for one trip.

    python3 -I tools/journey-reference/journeys.py BUNDLE ORIGIN DESTINATION "2027-02-10 16:30" [COUNT]

BUNDLE is a timetable bundle (schema version 1 or 2). ORIGIN and DESTINATION
are stop ids of top-level places. The time is Adelaide wall time. COUNT is how
many journeys to list (default 5).

Uses the limits the app uses: walking links of 400 m, at most 3 changes, a
change takes 120 s plus 1 s per metre, and a journey may start or end with a
walk. Walking links come from the bundle's `link` table. A version 1 bundle
has none, so there they are computed from stop positions the way the pipeline
computes that table.
"""
from __future__ import annotations

import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import router as R  # noqa: E402

LINK_METRES = 400
PARAMS = R.Params(max_rides=4, min_change=120, access_walk=True, penalty=300)


def main(argv: list[str]) -> int:
    if len(argv) not in (5, 6):
        print(__doc__, file=sys.stderr)
        return 2
    bundle, origin, destination, when_text = argv[1], int(argv[2]), int(argv[3]), argv[4]
    count = int(argv[5]) if len(argv) == 6 else 5
    net = R.Network(bundle)
    if not net.load_links():
        net.build_links(LINK_METRES)
    when = R.local_datetime(when_text)
    day = R.Day(net, R.to_int(when.date()))
    journeys, _ = R.board(day, origin, destination, int(when.timestamp()) - day.zero, count, PARAMS)
    if not journeys:
        print("no journeys")
    for journey in journeys:
        print(R.describe(day, journey))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
