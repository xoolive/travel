"""Download a flight's trajectory from Flightradar24 (the fr24 project, with
its saved login), when no antenna recorded it.

    uv run -q --project ~/Documents/code/fr24 python Resources/fr24_track.py \
        "2026-12-07 08:55" --number KL1127 [--reg PH-NXE] [--origin EHAM] \
        [--destination EICK] [--out-dir DIR]

The flight is the one of that number (else of that aircraft) whose
scheduled departure (UTC) is nearest the time given. Written as Travel reads Flightradar24 exports:
`<yyyyMMdd>_<number>_<origin>_<destination>_(<fr24 id>).csv`, the columns of
traffic. Prints the file's path, as JSON, on stdout.

Exit codes: 3, Flightradar24 does not know the flight (or has no track yet);
4, Flightradar24 refused or failed (rate limit…)."""

from __future__ import annotations

import argparse
import csv
import json
import subprocess
import sys
import tempfile
from datetime import datetime, timedelta, timezone
from pathlib import Path


def fr24(*arguments: str) -> None:
    result = subprocess.run(["fr24", *arguments], capture_output=True, text=True)
    if result.returncode != 0:
        lines = [line for line in result.stderr.splitlines() if line.strip()]
        print(lines[-1] if lines else f"fr24 {arguments[0]} failed", file=sys.stderr)
        sys.exit(4)


def utc(text: str) -> datetime | None:
    if not text:
        return None
    return datetime.fromisoformat(text.replace("Z", "+00:00")).astimezone(timezone.utc)


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("departure", help="scheduled departure, UTC: yyyy-MM-dd HH:mm")
    parser.add_argument("--number")
    parser.add_argument("--reg")
    parser.add_argument("--origin")
    parser.add_argument("--destination")
    parser.add_argument(
        "--out-dir", type=Path, default=Path("~/Documents/data/travel/flightradar24")
    )
    options = parser.parse_args()
    if not options.number and not options.reg:
        parser.error("--number or --reg")
    # FR24 writes registrations with their dash (PH-BGQ); NM without.
    if options.reg and "-" not in options.reg:
        registration = options.reg.upper()
        for prefix in ("PH", "EI", "OO", "OY", "SE", "LN", "OH", "HB", "OE", "EC", "CS", "SP", "OK", "YR", "LZ", "SX", "TC", "VH", "JA", "HL", "B", "F", "G", "D", "I", "N"):
            if registration.startswith(prefix):
                options.reg = registration if prefix == "N" or prefix in ("JA", "HL") else f"{prefix}-{registration[len(prefix):]}"
                break
    what = options.number or options.reg
    wanted = datetime.strptime(options.departure, "%Y-%m-%d %H:%M").replace(tzinfo=timezone.utc)

    with tempfile.TemporaryDirectory() as folder:
        listing = Path(folder) / "list.csv"
        # Flights departed before this time: the flight, and a day after.
        until = int((max(wanted, datetime.now(timezone.utc)) + timedelta(days=1)).timestamp())
        fr24(
            "flight-list", *(["--flight", options.number] if options.number else ["--reg", options.reg]),
            "--limit", "20",
            "--timestamp", str(until), "-o", str(listing), "-f", "csv",
        )  # fmt: skip
        with listing.open() as handle:
            rows = [row for row in csv.DictReader(handle) if row.get("flight_id")]
        if options.origin:
            rows = [row for row in rows if row["origin"] == options.origin]
        if options.destination:
            rows = [row for row in rows if row["destination"] == options.destination]
        rows = [row for row in rows if utc(row["STOD"])]
        if not rows:
            print(f"Flightradar24 has no {what} flying yet", file=sys.stderr)
            sys.exit(3)
        row = min(rows, key=lambda row: abs(utc(row["STOD"]) - wanted))
        if abs(utc(row["STOD"]) - wanted) > timedelta(hours=18):
            print(f"Flightradar24 has no {what} near {options.departure}", file=sys.stderr)
            sys.exit(3)

        identifier = f"{int(row['flight_id']):x}"
        track = Path(folder) / "track.parquet"
        departed = utc(row["ATOD"])
        fr24(
            "playback", "--flight-id", identifier, "-o", str(track),
            *(["--timestamp", str(int(departed.timestamp()))] if departed else []),
        )  # fmt: skip
        import polars as pl

        points = pl.read_parquet(track).sort("timestamp")
        if points.is_empty():
            print(f"Flightradar24 has no track for {what} yet", file=sys.stderr)
            sys.exit(3)

    icao24 = f"{int(row['icao24']):06x}" if row.get("icao24") else ""
    day = utc(row["STOD"]).strftime("%Y%m%d")
    directory = options.out_dir.expanduser()
    directory.mkdir(parents=True, exist_ok=True)
    path = directory / f"{day}_{row['number']}_{row['origin']}_{row['destination']}_({identifier}).csv"
    columns = [
        "timestamp", "icao24", "latitude", "longitude", "ground_speed", "track",
        "vertical_rate", "callsign", "squawk", "altitude", "flight_id", "number",
        "origin", "destination", "registration", "typecode",
    ]  # fmt: skip
    temporary = path.with_name(f".{path.name}.tmp")
    with temporary.open("w", newline="") as handle:
        writer = csv.writer(handle)
        writer.writerow(columns)
        for point in points.iter_rows(named=True):
            stamp = datetime.fromtimestamp(point["timestamp"], timezone.utc)
            writer.writerow([
                stamp.strftime("%Y-%m-%d %H:%M:%S"), icao24, point["latitude"], point["longitude"],
                point["ground_speed"], point["track"], point.get("vertical_speed"),
                row["callsign"], point.get("squawk") or "",
                point["altitude"], identifier, row["number"], row["origin"], row["destination"],
                row["registration"], row["typecode"],
            ])  # fmt: skip
    temporary.replace(path)
    print(json.dumps({
        "flight": str(path), "points": points.height, "status": row["status"],
        "last": float(points["timestamp"].max()),
    }))  # fmt: skip


if __name__ == "__main__":
    main()
