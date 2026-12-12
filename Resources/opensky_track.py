"""Download a flight's raw Mode S messages from the OpenSky Network (Trino,
with pyopensky's saved login), when no antenna recorded it, and decode
them with decode1090 as jet1090 would have.

    uv run -q --project ~/Documents/code/pyopensky python Resources/opensky_track.py \
        484cb7 1796620800 1796629200 --number KL1448 --origin LFBO --destination EHAM

Every raw table of the aircraft between the two times (UTC, seconds):
ADS-B positions, velocities, identifications and operational status, TIS-B
and ADS-R (DF18), all-call and roll-call replies (squawk, altitude, Comm-B:
selected altitude, speeds, heading…), ACAS. Kept with each frame: the
receivers that heard it and when (`metadata`).

By the hour, as OpenSky partitions its tables (and as traffic PR #580
batches its queries): an hour is cached once complete (OpenSky ingests it
late; an hour asked for less than 3 hours after its end is asked again
the next time), so downloading again later only fetches what is missing.

Writes `raw/<year>/<name>_opensky.jsonl.zst` (the frames) and, decoded,
`rs1090/<year>/<name>_opensky.jsonl.zst`, name `<yyyyMMdd>_<number>_
<origin>_<destination>`. decode1090: `TRAVEL_DECODE1090`, else the one
built in ~/Documents/code/jet1090 (the version in development), else PATH.

Prints the decoded file's path, as JSON, on stdout. Exit codes: 3, OpenSky
has nothing for the aircraft then; 4, OpenSky or decode1090 failed."""

from __future__ import annotations

import argparse
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
from datetime import datetime, timedelta, timezone
from pathlib import Path

DATA = Path("~/Documents/data/travel").expanduser()
CACHE = Path("~/Library/Caches/travel/opensky").expanduser()
# An hour is complete in OpenSky's tables this long after it ends.
SETTLED = timedelta(hours=3)


def decoder() -> str:
    for candidate in (
        os.environ.get("TRAVEL_DECODE1090"),
        str(Path("~/Documents/code/jet1090/target/release/decode1090").expanduser()),
        shutil.which("decode1090"),
    ):
        if candidate and os.access(candidate, os.X_OK):
            return candidate
    print("decode1090 not found", file=sys.stderr)
    sys.exit(4)


def receivers(value) -> list[dict]:
    """The receivers of a frame, [{serial, mintime}], whatever the table
    gave: dicts (pyopensky's SensorRow), rows, or nothing."""
    result = []
    for entry in value if isinstance(value, (list, tuple)) or hasattr(value, "tolist") else []:
        if isinstance(entry, dict) and "serial" in entry:
            result.append({"serial": int(entry["serial"]), "mintime": float(entry.get("mintime") or 0)})
        elif isinstance(entry, (list, tuple)) and len(entry) >= 2:
            result.append({"serial": int(entry[0]), "mintime": float(entry[1] or 0)})
    return result


def hour_frames(trino, icao24: str, start: datetime, stop: datetime):
    """The frames of every raw table in [start, stop): mintime, rawmsg,
    sensors."""
    import pandas as pd
    from pyopensky.schema import (
        AcasData4,
        AllcallRepliesData4,
        IdentificationData4,
        OperationalStatusData4,
        PositionData4,
        RollcallRepliesData4,
        VelocityData4,
    )

    frames = []
    for table in (
        PositionData4, VelocityData4, IdentificationData4, OperationalStatusData4,
        RollcallRepliesData4, AllcallRepliesData4, AcasData4,
    ):  # fmt: skip
        frame = trino.rawdata(
            start, stop, icao24=icao24, Table=table, cached=False, extra_columns=(table.sensors,)
        )
        if frame is not None and not frame.empty:
            frames.append(frame[["mintime", "rawmsg", "sensors"]])
    # TIS-B and ADS-R about the aircraft (DF18): another view, keyed by address.
    try:
        df18 = trino.history_df18(start, stop, address=icao24, cached=False)
        if df18 is not None and not df18.empty:
            frames.append(df18[["mintime", "rawmsg", "sensors"]])
    except Exception as error:  # noqa: BLE001 (a development view)
        print(f"OpenSky DF18: {error}".splitlines()[0], file=sys.stderr)
    if not frames:
        return pd.DataFrame(columns=["mintime", "rawmsg", "sensors"])
    frame = pd.concat(frames, ignore_index=True)
    frame["sensors"] = [json.dumps(receivers(value)) for value in frame["sensors"]]
    frame["mintime"] = [t.timestamp() if hasattr(t, "timestamp") else float(t) for t in frame["mintime"]]
    # The same frame heard again later is another message (PR #580).
    return frame.drop_duplicates(subset=["mintime", "rawmsg"])


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("icao24")
    parser.add_argument("start", type=float)
    parser.add_argument("stop", type=float)
    parser.add_argument("--number", default="")
    parser.add_argument("--origin", default="")
    parser.add_argument("--destination", default="")
    parser.add_argument("--out-dir", type=Path, default=DATA)
    options = parser.parse_args()
    icao24 = options.icao24.lower()
    start = datetime.fromtimestamp(options.start, timezone.utc)
    stop = datetime.fromtimestamp(options.stop, timezone.utc)
    now = datetime.now(timezone.utc)
    decode1090 = decoder()

    # pyopensky and Trino print progress on stdout, which carries our result.
    stdout = os.dup(1)
    os.dup2(2, 1)
    try:
        import pandas as pd
        from pyopensky.trino import Trino

        trino = None
        CACHE.mkdir(parents=True, exist_ok=True)
        hours = []
        hour = start.replace(minute=0, second=0, microsecond=0)
        while hour < stop:
            end = hour + timedelta(hours=1)
            cached = CACHE / f"{icao24}_{hour:%Y%m%d%H}.parquet"
            if cached.exists():
                frame = pd.read_parquet(cached)
            else:
                trino = trino or Trino()
                frame = hour_frames(trino, icao24, hour, end)
                if now - end >= SETTLED:
                    temporary = cached.with_suffix(".tmp")
                    frame.to_parquet(temporary)
                    temporary.replace(cached)
            hours.append(frame)
            hour = end
    except Exception as error:  # noqa: BLE001
        print(f"OpenSky: {error}".splitlines()[0], file=sys.stderr)
        sys.exit(4)
    finally:
        sys.stdout.flush()
        os.dup2(stdout, 1)

    frames = pd.concat(hours, ignore_index=True)
    frames = frames[(frames["mintime"] >= options.start) & (frames["mintime"] < options.stop)]
    frames = frames.sort_values("mintime")
    if frames.empty:
        print(f"OpenSky has nothing for {icao24} then", file=sys.stderr)
        sys.exit(3)

    name = "_".join(
        x for x in (start.strftime("%Y%m%d"), options.number, options.origin, options.destination, "opensky") if x
    )
    year = start.strftime("%Y")
    raw = options.out_dir.expanduser() / "raw" / year / f"{name}.jsonl.zst"
    decoded = options.out_dir.expanduser() / "rs1090" / year / f"{name}.jsonl.zst"
    raw.parent.mkdir(parents=True, exist_ok=True)
    decoded.parent.mkdir(parents=True, exist_ok=True)

    with tempfile.TemporaryDirectory() as folder:
        plain = Path(folder) / "raw.jsonl"
        with plain.open("w") as handle:
            for t, frame, sensors in zip(frames["mintime"], frames["rawmsg"], frames["sensors"]):
                # OpenSky's serials are signed 32-bit integers; decode1090
                # reads unsigned ones and skips the lines it cannot read.
                metadata = [
                    {"system_timestamp": float(s["mintime"]), "serial": int(s["serial"]) & 0xFFFFFFFF, "name": "opensky"}
                    for s in json.loads(sensors or "[]")
                    if s["mintime"]
                ] or [{"system_timestamp": float(t), "serial": 0, "name": "opensky"}]
                line = {"timestamp": float(t), "frame": frame, "metadata": metadata}
                handle.write(json.dumps(line, separators=(",", ":")) + "\n")
        subprocess.run(["zstd", "-q", "-f", "-19", str(plain), "-o", str(raw)], check=True)
        output = Path(folder) / "decoded.jsonl.zst"
        reference = options.origin or None
        result = subprocess.run(
            [decode1090, "file", str(plain), "--input-order=false", "--output", str(output)]
            + (["--reference", reference] if reference else []),
            capture_output=True, text=True,
        )  # fmt: skip
        if result.returncode != 0:
            lines = [line for line in result.stderr.splitlines() if line.strip()]
            print(f"decode1090: {lines[-1] if lines else result.returncode}", file=sys.stderr)
            sys.exit(4)
        shutil.move(output, decoded)

    print(json.dumps({
        "flight": str(decoded), "raw": str(raw), "messages": len(frames),
        "last": float(frames["mintime"].max()), "decoder": decode1090,
        "elapsed": round(time.process_time(), 1),
    }))  # fmt: skip


if __name__ == "__main__":
    main()
