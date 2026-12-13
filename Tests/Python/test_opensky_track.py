"""Offline: uv run --no-project --with 'rs1090==0.8.1' -m unittest discover -s Tests/Python"""

import json
import subprocess
import tempfile
import unittest
from pathlib import Path

from Resources.opensky_track import airport_reference, write_recordings


def read_jsonl(path):
    text = subprocess.check_output(["zstd", "-dc", str(path)], text=True)
    return [json.loads(line) for line in text.splitlines()]


class OpenSkyRecordingTests(unittest.TestCase):
    def test_decoded_recording_keeps_positions_commb_and_reception_metadata(self):
        start = 1_700_000_000.0
        rows = [
            (start, "90343652300003eeda6de84f1ad2", '[]'),  # DF18 BDS 0,6 near Madrid
            (start + 1, "8D40621D58C382D690C8AC2863A7", '[]'),  # airborne CPR even
            (start + 2, "8D40621D58C382D690C8AC2863A6", '[]'),  # invalid CRC
            (start + 3, "8D40621D58C386435CC412692AD6", '[]'),  # airborne CPR odd
            (start + 3, "A0001838CA380031440000F24177", '[{"serial":-1,"mintime":1700000003.25}]'),
            (start + 4, "not hex", '[]'),
            (start + 5, "5d3c6dd0e33c86", '[]'),  # DF11 all-call
        ]
        with tempfile.TemporaryDirectory() as directory:
            raw = Path(directory) / "raw.jsonl.zst"
            decoded = Path(directory) / "decoded.jsonl.zst"
            reference = airport_reference("LEMD")
            self.assertIsNotNone(reference)
            write_recordings(rows, raw, decoded, reference)
            captures = read_jsonl(raw)
            messages = read_jsonl(decoded)

        self.assertEqual([entry["frame"] for entry in captures], [row[1] for row in rows])
        self.assertEqual([entry["timestamp"] for entry in captures], [row[0] for row in rows])
        surface, even, odd, commb, all_call = messages
        self.assertEqual((surface["df"], surface["bds"]), ("18", "06"))
        self.assertAlmostEqual(surface["latitude"], 40.47488, places=4)
        self.assertAlmostEqual(surface["longitude"], -3.57068, places=4)
        self.assertEqual((even["bds"], odd["bds"]), ("05", "05"))
        self.assertAlmostEqual(odd["latitude"], 52.26578, places=4)
        self.assertAlmostEqual(odd["longitude"], 3.93891, places=4)
        self.assertEqual(commb["df"], "20")
        self.assertEqual(commb["bds40"]["selected_mcp"], 38000)
        self.assertEqual(odd["metadata"], [{"system_timestamp": start + 3, "serial": 0, "name": "opensky"}])
        self.assertEqual(commb["metadata"], [{"system_timestamp": start + 3.25, "serial": 4294967295, "name": "opensky"}])
        self.assertEqual(all_call["df"], "11")

    def test_no_decodable_frames_still_keeps_raw_recording(self):
        with tempfile.TemporaryDirectory() as directory:
            raw = Path(directory) / "raw.jsonl.zst"
            decoded = Path(directory) / "decoded.jsonl.zst"
            with self.assertRaisesRegex(ValueError, "decoded no Mode S messages"):
                write_recordings([(1.0, "bad", "[]")], raw, decoded, None)
            self.assertEqual(read_jsonl(raw)[0]["frame"], "bad")
            self.assertFalse(decoded.exists())
