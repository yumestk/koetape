"""Deterministic signal tests. Fixtures only exist in temporary directories."""
from array import array
import json
import math
from pathlib import Path
import random
import subprocess
import sys
import tempfile
import unittest
import wave


MARKERS = (1.0, 7.0, 13.0)
TOOL = Path(__file__).with_name("diagnose-sync")


def make_wav(path, rate, events, channels=1, gain=1, noise=0, different=False):
    rng = random.Random(403 if different else 727)
    pcm = array("h", (round(noise * rng.uniform(-1, 1)) for _ in range(rate * 15)))
    for start in events:
        for i in range(rate // 4):
            t = i / rate
            phase = 1250 * t - 2250 * t * t if different else 250 * t + 3000 * t * t
            value = round(12_000 * gain * math.sin(math.pi * t / .25)**2 * math.sin(2 * math.pi * phase))
            pcm[round(start * rate) + i] += value
    if channels == 2:
        pcm = array("h", (value for sample in pcm for value in (sample, sample // 2)))
    with wave.open(str(path), "wb") as wav:
        wav.setparams((channels, 2, rate, 0, "NONE", "not compressed"))
        wav.writeframes(pcm.tobytes())


class SyncTests(unittest.TestCase):
    def diagnose(self, offsets=(0, 0, 0), rate=48000, noise=0, gain=1, different=False,
                 repeat=False, metadata=False, auto=False):
        with tempfile.TemporaryDirectory() as temp:
            directory = Path(temp)
            make_wav(directory / "system.wav", 48000, MARKERS, channels=2)
            events = [t + delta for t, delta in zip(MARKERS, offsets)]
            if repeat:
                events += [t + .27 for t in events]
            make_wav(directory / "microphone.wav", rate, events, noise=noise,
                     gain=gain, different=different)
            if metadata:
                timeline = {"schemaVersion": 1, "hostClock": "mach_absolute_time (Core Audio host ticks)",
                            "hostClockOrigin": 100, "stopReason": "user-stop", "issues": []}
                for name, hz, channels, zero in (("system", 48000, 2, .010), ("microphone", rate, 1, .080)):
                    timeline[name] = {"file": name + ".wav", "fileFrames": hz * 15, "sampleRateHz": hz,
                                      "channels": channels, "hostGapCount": 0, "hostNonIncreasingCount": 0,
                                      "deviceDiscontinuityCount": 0,
                                      "anchors": [{"fileFrame": second * hz,
                                                   "hostSecondsFromSessionStart": zero + second}
                                                  for second in range(15)]}
                (directory / "timeline.json").write_text(json.dumps(timeline))
            command = [sys.executable, str(TOOL), temp, "--json"]
            if auto:
                command += ["--middle"]
            else:
                for t in MARKERS:
                    command += ["--at", str(t)]
            return json.loads(subprocess.check_output(command))

    def assert_offsets(self, report, expected):
        for event, value in zip(report["events"], expected):
            self.assertNotEqual(event["confidence"], "uncertain", event)
            self.assertAlmostEqual(event["file_offset_ms"], value, delta=0.55)

    def test_fixed_offsets(self):
        for offset in (0, .050, -.050):
            with self.subTest(offset=offset):
                report = self.diagnose((offset,) * 3)
                self.assert_offsets(report, (offset * 1000,) * 3)
                self.assertAlmostEqual(report["drift"]["file_change_ms"], 0, delta=.5)

    def test_drift(self):
        report = self.diagnose((.010, .013, .016), auto=True)
        self.assert_offsets(report, (10, 13, 16))
        self.assertAlmostEqual(report["drift"]["file_change_ms"], 6, delta=.6)
        self.assertAlmostEqual(report["drift"]["file_ppm"], 500, delta=50)

    def test_rate_gain_noise_and_metadata(self):
        report = self.diagnose((-.050,) * 3, rate=44100, gain=.25, noise=400, metadata=True)
        self.assert_offsets(report, (-50,) * 3)
        self.assertAlmostEqual(report["estimated_mic_minus_system_wav_zero_ms"], 70, places=5)
        for event in report["events"]:
            self.assertAlmostEqual(event["host_offset_ms"], 20, delta=.55)

    def test_no_common_event(self):
        report = self.diagnose(different=True)
        self.assertTrue(all(e["confidence"] == "uncertain" for e in report["events"]))
        self.assertIsNone(report["drift"])

    def test_repeat_ambiguity(self):
        report = self.diagnose(repeat=True)
        self.assertTrue(all("竞争" in e.get("reason", "") for e in report["events"]))
        self.assertIsNone(report["drift"])


if __name__ == "__main__":
    unittest.main()
