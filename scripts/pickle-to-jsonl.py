#!/usr/bin/env python3
"""Convert a pandas pickle of decoded ADS-B / EHS state vectors (Python's
traffic, 2019) to JSON lines Travel reads as a recording: one line per row,
seconds since 1970, jet1090's field names, missing values left out.

Needs a pandas older than 2 to read the pickle, for instance:
  uv run --python 3.11 --with "pandas<2" scripts/pickle-to-jsonl.py IN.pkl.gz OUT.jsonl
"""
import json
import math
import sys

import pandas as pd

RENAME = {"selected_mcp": "selected_altitude", "vertical_rate_barometric": "vrate_barometric",
          "vertical_rate_inertial": "vrate_inertial"}
KEEP = {"icao24", "callsign", "latitude", "longitude", "altitude", "geoaltitude", "groundspeed", "track",
        "vertical_rate", "IAS", "TAS", "Mach", "heading", "roll", "track_rate", "squawk",
        "selected_altitude", "selected_fms", "barometric_setting", "vrate_barometric", "vrate_inertial"}


def main(source, target):
    frame = pd.read_pickle(source)
    frame = getattr(frame, "data", frame)  # a traffic Flight or Traffic wraps its DataFrame
    print(f"{len(frame)} rows, columns: {', '.join(map(str, frame.columns))}", file=sys.stderr)
    count = 0
    with open(target, "w") as out:
        for row in frame.rename(columns=RENAME).to_dict("records"):
            stamp = row.get("timestamp")
            if stamp is None or pd.isna(stamp):
                continue
            message = {"timestamp": pd.Timestamp(stamp).timestamp()}
            for key, value in row.items():
                if key not in KEEP or value is None:
                    continue
                if isinstance(value, float) and math.isnan(value):
                    continue
                if hasattr(value, "item"):
                    value = value.item()
                if key == "squawk":
                    value = f"{int(value):04d}"
                message[key] = value
            out.write(json.dumps(message, separators=(",", ":")) + "\n")
            count += 1
    print(f"wrote {count} lines to {target}", file=sys.stderr)


if __name__ == "__main__":
    main(sys.argv[1], sys.argv[2])
