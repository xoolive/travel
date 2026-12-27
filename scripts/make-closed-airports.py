"""Closed airports with their former codes, from OurAirports.

OurAirports keeps a closed airport under an identifier of its own (HK-0099
for Kai Tak) and lists the codes it had in its keywords (VHHX, HKG): only
the closed airports with a former ICAO code are kept, for the airport layer
(an option of the settings) and the trips of the history.

    curl -O https://davidmegginson.github.io/ourairports-data/airports.csv
    python3 scripts/make-closed-airports.py airports.csv > Resources/closed-airports.json
"""

import csv
import json
import re
import sys

ICAO = re.compile(r"^[A-Z]{4}$")
IATA = re.compile(r"^[A-Z]{3}$")
# A keyword in capitals that is not a code
WORDS = {"BASE", "FIELD", "AFB", "RAF", "NAS", "USAF", "ARMY", "NAVY", "STRIP"}


def codes(row: dict) -> tuple[str | None, str | None]:
    """The former ICAO and IATA codes of an airport, from its keywords."""
    tokens = [t.strip() for t in row["keywords"].split(",")]
    tokens += [w for t in tokens for w in t.split()]
    icao = [t for t in tokens if ICAO.match(t) and t not in WORDS and not t.startswith("X")]
    iata = [t for t in tokens if IATA.match(t) and t not in WORDS]
    # the ICAO code of its region first (LF… in France)
    region = row["gps_code"][:1] or row["iso_region"][:1]
    icao.sort(key=lambda c: c[0] != region)
    # the last IATA code: Tempelhof is "BER, EDDI, THF"
    return (icao[0] if icao else None), (iata[-1] if iata else row["iata_code"] or None)


def main(path: str) -> None:
    out = []
    with open(path, newline="", encoding="utf-8") as f:
        for row in csv.DictReader(f):
            if row["type"] != "closed":
                continue
            icao, iata = codes(row)
            if icao is None:
                continue
            out.append(
                {
                    "ident": row["ident"],
                    "icao": icao,
                    "iata": iata,
                    "name": row["name"],
                    "lat": round(float(row["latitude_deg"]), 6),
                    "lon": round(float(row["longitude_deg"]), 6),
                    "alt": int(row["elevation_ft"]) if row["elevation_ft"] else None,
                    "country": row["iso_country"],
                }
            )
    out.sort(key=lambda a: a["icao"])
    json.dump(out, sys.stdout, ensure_ascii=False, indent=0)
    sys.stdout.write("\n")
    print(f"{len(out)} closed airports", file=sys.stderr)


if __name__ == "__main__":
    main(sys.argv[1])
