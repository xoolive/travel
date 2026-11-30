#!/usr/bin/env python3
"""Rewrite AIS recordings written by pyais with text timestamps
("2024-11-07 06:31:24.115164", UTC) the way ship162 writes them now:
seconds since 1970, latitude/longitude, status and ship type as text.
Writes <stem>_ship162.jsonl beside each file; the original is kept.

usage: ais-text-timestamps.py FILE.jsonl...
"""
import json
import sys
from datetime import datetime, timezone
from pathlib import Path

STATUS = [
    "Under way using engine", "At anchor", "Not under command", "Restricted manoeuverability",
    "Constrained by her draught", "Moored", "Aground", "Engaged in fishing", "Under way sailing",
    "Reserved for HSC", "Reserved for WIG", "Power-driven vessel towing astern",
    "Power-driven vessel pushing ahead or towing alongside", "Reserved", "AIS-SART is active", "Undefined",
]
SHIP_TYPES = {
    30: "Fishing", 31: "Towing", 32: "Towing", 33: "Dredging or underwater ops", 34: "Diving ops",
    35: "Military ops", 36: "Sailing", 37: "Pleasure Craft", 50: "Pilot Vessel", 51: "Search and Rescue vessel",
    52: "Tug", 53: "Port Tender", 54: "Anti-pollution equipment", 55: "Law Enforcement", 58: "Medical Transport",
    59: "Noncombatant ship",
}
DECADES = {2: "Wing in ground (WIG)", 4: "High speed craft (HSC)", 6: "Passenger", 7: "Cargo", 8: "Tanker", 9: "Other Type"}


def ship_type(code):
    if not isinstance(code, int) or code == 0:
        return code
    return SHIP_TYPES.get(code) or DECADES.get(code // 10) or code


def convert(message):
    stamp = message.get("timestamp")
    if not isinstance(stamp, str):
        return message
    when = datetime.fromisoformat(stamp).replace(tzinfo=timezone.utc)
    result = {"timestamp": round(when.timestamp(), 6)}
    for key, value in message.items():
        if key == "timestamp":
            continue
        if key == "lat":
            if value is not None and abs(value) <= 90:
                result["latitude"] = value
        elif key == "lon":
            if value is not None and abs(value) <= 180:
                result["longitude"] = value
        elif key == "status" and isinstance(value, int) and 0 <= value < len(STATUS):
            result["status"] = STATUS[value]
        elif key == "ship_type":
            result["ship_type"] = ship_type(value)
        else:
            result[key] = value
    return result


def main(paths):
    for path in map(Path, paths):
        target = path.with_name(path.stem + "_ship162.jsonl")
        count = 0
        with path.open() as source, target.open("w") as out:
            for line in source:
                line = line.strip()
                if not line:
                    continue
                out.write(json.dumps(convert(json.loads(line)), separators=(",", ":"), ensure_ascii=False) + "\n")
                count += 1
        print(f"wrote {target.name}: {count} messages")


if __name__ == "__main__":
    main(sys.argv[1:])
