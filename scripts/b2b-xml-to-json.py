#!/usr/bin/env python3
"""Convert NM B2B flight replies saved as XML (b2b/<year>/<day>_AT<id>_<callsign>_<from>_<to>.xml)
to the JSON Travel reads (<day>_AT<id>_<from>_<to>.json, {"data": {"flight": ...}}), the way
xmltodict writes it: repeated elements become lists, text stays text. Existing JSON is kept.

usage: b2b-xml-to-json.py FILE.xml...
"""
import json
import re
import sys
import xml.etree.ElementTree as ET
from pathlib import Path


def convert(element):
    children = list(element)
    if not children:
        return element.text
    result = {}
    for child in children:
        tag = child.tag.split("}")[-1]
        value = convert(child)
        if tag in result:
            if not isinstance(result[tag], list):
                result[tag] = [result[tag]]
            result[tag].append(value)
        else:
            result[tag] = value
    return result


def main(paths):
    failed = 0
    for path in map(Path, paths):
        match = re.fullmatch(r"(\d{8})_(AT\d+)_[A-Z0-9]+_([A-Z0-9]{4})_([A-Z0-9]{4})", path.stem)
        if not match:
            print(f"skipped (name): {path}", file=sys.stderr)
            failed += 1
            continue
        target = path.with_name("_".join(match.groups()) + ".json")
        if target.exists():
            print(f"exists: {target.name}")
            continue
        try:
            root = ET.parse(path).getroot()
        except ET.ParseError as error:
            print(f"error: {path.name}: {error}", file=sys.stderr)
            failed += 1
            continue
        flight = convert(root)
        if root.tag.split("}")[-1] != "flight" or "icaoRoute" not in flight:
            print(f"error: {path.name}: no flight with an ICAO route", file=sys.stderr)
            failed += 1
            continue
        target.write_text(json.dumps({"data": {"flight": flight}}, indent=1))
        print(f"wrote {target.name}")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
