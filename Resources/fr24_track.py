"""Download a flight's trajectory from Flightradar24 (the fr24 project, with
its saved login), when no antenna recorded it.

    uv run -q --project ~/Documents/code/fr24 python Resources/fr24_track.py \
        "2026-12-07 08:55" --number KL1127 [--reg PH-NXE] [--origin EHAM] \
        [--destination EICK] [--out-dir DIR]

The flight is the one of that number (else of that aircraft) whose
scheduled departure (UTC) is nearest the time given. Written as the fr24 TUI
saves it, the playback API's reply as JSON (track points with their EMS:
IAS, TAS, Mach, selected altitudes, roll…), named
`<yyyyMMdd>_<number>_<origin>_<destination>_(<fr24 id>).json`. Prints the
file's path, as JSON, on stdout.

Exit codes: 3, Flightradar24 does not know the flight (or has no track yet);
4, Flightradar24 refused or failed (rate limit…)."""

from __future__ import annotations

import argparse
import asyncio
import json
import sys
import time
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import NoReturn


# The access token of the last login (about a month): Flightradar24 answers
# logins in quick succession with HTTP 429.
TOKEN = Path("~/Library/Caches/travel/fr24-token.json").expanduser()


def fail(error: object) -> NoReturn:
    print(f"Flightradar24: {error}", file=sys.stderr)
    sys.exit(4)


async def login(client) -> None:  # noqa: ANN001
    """With the cached token while valid for another hour, else with fr24's
    saved login (fr24.conf), the token then cached."""
    try:
        saved = json.loads(TOKEN.read_text())
        if saved["expires"] > time.time() + 3600:
            await client.login({"subscriptionKey": saved["subscriptionKey"], "token": saved["token"]})
            if client.http.auth is not None:
                return
    except (OSError, ValueError, KeyError):
        pass
    await client.login()
    data = (client.http.auth or {}).get("userData") or {}
    if data.get("accessToken"):
        TOKEN.parent.mkdir(parents=True, exist_ok=True)
        TOKEN.touch(mode=0o600)
        TOKEN.write_text(json.dumps({
            "subscriptionKey": data["subscriptionKey"], "token": data["accessToken"],
            "expires": data.get("dateExpires") or time.time() + 86400,
        }))  # fmt: skip


def utc(text: str | datetime | None) -> datetime | None:
    if not text:
        return None
    if isinstance(text, datetime):
        return text.astimezone(timezone.utc)
    return datetime.fromisoformat(text.replace("Z", "+00:00")).astimezone(timezone.utc)


async def main() -> None:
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

    from fr24 import FR24

    async with FR24() as client:
        try:
            await login(client)
            # The 20 flights before a day after the wanted departure (not after
            # now: an old flight would be 20 flights back from today, never
            # reached).
            until = int((wanted + timedelta(days=1)).timestamp())

            async def candidates(**key: str) -> list[dict]:
                result = await client.flight_list.fetch(**key, limit=20, timestamp=until)
                found = [row for row in result.to_polars().to_dicts() if row.get("flight_id")]
                if options.origin:
                    found = [row for row in found if row["origin"] == options.origin]
                if options.destination:
                    found = [row for row in found if row["destination"] == options.destination]
                return [row for row in found if utc(row["STOD"])]

            rows = await candidates(flight=options.number) if options.number else []
            # By the aircraft when the number finds nothing (codeshares, numbers
            # FR24 files under another airline).
            if not rows and options.reg:
                rows = await candidates(reg=options.reg)
            if not rows:
                print(f"Flightradar24 has no {what} flying yet", file=sys.stderr)
                sys.exit(3)
            row = min(rows, key=lambda row: abs(utc(row["STOD"]) - wanted))
            if abs(utc(row["STOD"]) - wanted) > timedelta(hours=18):
                print(f"Flightradar24 has no {what} near {options.departure}", file=sys.stderr)
                sys.exit(3)

            identifier = f"{int(row['flight_id']):x}"
            departed = utc(row["ATOD"])
            result = await client.playback.fetch(
                flight_id=identifier,
                timestamp=int(departed.timestamp()) if departed else None,
            )
            reply = result.to_dict()
            track = ((reply.get("result") or {}).get("response") or {}).get("data", {}).get("flight", {}).get("track") or []
        except SystemExit:
            raise
        except Exception as error:  # rate limit, refused login, network
            fail(error)
    if not track:
        print(f"Flightradar24 has no track for {what} yet", file=sys.stderr)
        sys.exit(3)

    day = utc(row["STOD"]).strftime("%Y%m%d")
    directory = options.out_dir.expanduser()
    directory.mkdir(parents=True, exist_ok=True)
    path = directory / f"{day}_{row['number']}_{row['origin']}_{row['destination']}_({identifier}).json"
    temporary = path.with_name(f".{path.name}.tmp")
    temporary.write_text(json.dumps(reply, indent=2))
    temporary.replace(path)
    print(json.dumps({
        "flight": str(path), "points": len(track), "status": row["status"],
        "last": float(max(point["timestamp"] for point in track)),
    }))  # fmt: skip


if __name__ == "__main__":
    asyncio.run(main())
