# Reference journey planner

A Python prototype of the journey planner, kept as the reference the Swift
planner (`Packages/TorrensKit/Sources/TorrensTimetable/Planner/`) is checked
against. Standard library only. It is not part of the app or the pipeline.

- `router.py`: range-RAPTOR over a bundle's patterns and timings.
- `verify.py`: checks a journey against raw GTFS tables, without the bundle.
- `journeys.py`: prints the journeys for one trip.

```bash
python3 -I tools/journey-reference/journeys.py bundle.sqlite 6665 50035 "2027-02-10 16:30" 5
```

The planner's rules are in the documentation of `TimetableQuerying.journeys`
(`Packages/TorrensKit/Sources/TorrensCore/Protocols.swift`).
