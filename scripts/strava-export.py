# /// script
# requires-python = ">=3.11"
# dependencies = ["duckdb", "stravalib"]
# ///
"""Export a Strava activity as a track Travel replays.

    uv run scripts/strava-export.py ACTIVITY_ID [OUT_DIR]

Positions come from the `strava_streams` table of the website's DuckDB
(~/Documents/writing/xoolive.github.io/data/places.duckdb, one sample per
second, time in seconds from the start); the start time, which the table
does not keep, from the Strava API with the tokens in
~/.cache/strava_tokens.json. Writes
OUT_DIR/strava_<yyyymmdd>_<HHMMSS>_<id>.csv (UTC): timestamp,latitude,longitude,
with the activity's name in a first comment line.
"""

import json
import sys
from pathlib import Path

import duckdb
from stravalib import Client

DB = Path("~/Documents/writing/xoolive.github.io/data/places.duckdb").expanduser()
TOKENS = Path("~/.cache/strava_tokens.json").expanduser()


def main() -> None:
    activity_id = int(sys.argv[1])
    out_dir = Path(sys.argv[2] if len(sys.argv) > 2 else "~/Documents/data/travel/strava").expanduser()
    with duckdb.connect(str(DB), read_only=True) as con:
        row = con.execute(
            "SELECT samples FROM strava_streams WHERE activity_id = ?", [activity_id]
        ).fetchone()
    if row is None:
        sys.exit(f"activity {activity_id} has no stream in {DB}")
    samples = json.loads(row[0])

    tokens = json.loads(TOKENS.read_text())
    client = Client(
        access_token=tokens["access_token"],
        refresh_token=tokens["refresh_token"],
        token_expires=tokens["expires_at"],
    )
    activity = client.get_activity(activity_id)
    start = activity.start_date.timestamp()

    out_dir.mkdir(parents=True, exist_ok=True)
    stamp = activity.start_date.strftime("%Y%m%d_%H%M%S")
    out = out_dir / f"strava_{stamp}_{activity_id}.csv"
    with out.open("w") as f:
        f.write(f"# {activity.name} ({activity.sport_type.root if activity.sport_type else ''})\n")
        f.write("timestamp,latitude,longitude\n")
        for latitude, longitude, seconds in samples:
            f.write(f"{start + seconds:.0f},{latitude:.6f},{longitude:.6f}\n")
    print(f"{out}: {len(samples)} samples from {activity.start_date.isoformat()}")


if __name__ == "__main__":
    main()
