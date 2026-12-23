"""A reader for the bundle's shape blobs, written from schema/bundle.sql alone.

Kept apart from torrens_pipeline.shapes on purpose: the tests check the
pipeline's encoder against this, the way the app's reader will see it.
"""


def _varints(blob):
    values, value, shift = [], 0, 0
    for byte in blob:
        value |= (byte & 0x7F) << shift
        shift += 7
        if not byte & 0x80:
            values.append(value)
            value, shift = 0, 0
    assert shift == 0, "the blob ends in the middle of a number"
    return values


def points(blob):
    """shape.points as [(lat, lon)] in whole 1e-5 degrees."""
    steps = [(value >> 1) if value % 2 == 0 else -((value + 1) >> 1) for value in _varints(blob)]
    assert len(steps) % 2 == 0
    out, lat, lon = [], 0, 0
    for d_lat, d_lon in zip(steps[0::2], steps[1::2]):
        lat, lon = lat + d_lat, lon + d_lon
        out.append((lat, lon))
    return out


def stops(blob):
    """shape.stops as the index into points of each stop, in seq order."""
    out, index = [], 0
    for increase in _varints(blob):
        index += increase
        out.append(index)
    return out


def line_of_trip(db, trip_id):
    """(points, stops) of the line a trip follows, or None: the lookup the schema describes."""
    row = db.execute(
        "SELECT s.points, s.stops FROM trip t JOIN shape s ON s.id = COALESCE("
        "(SELECT shape_id FROM trip_shape WHERE trip_id = t.id), (SELECT shape_id FROM pattern_shape WHERE pattern_id = t.pattern)) "
        "WHERE t.id = ?",
        (trip_id,),
    ).fetchone()
    return None if row is None else (points(row[0]), stops(row[1]))
