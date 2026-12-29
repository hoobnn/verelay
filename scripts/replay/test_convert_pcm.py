"""Offline checks for macOS replay conversion without ffmpeg or a service client."""

import struct
import subprocess
import sys
import tempfile
import unittest
import wave
from pathlib import Path


@unittest.skipUnless(sys.platform == "darwin", "requires macOS afconvert")
class ReplayPCMTests(unittest.TestCase):
    def test_one_second_of_headerless_mono_int16(self):
        converter = Path(__file__).with_name("convert-pcm.sh")
        for rate, channels in [(16000, 1), (44100, 2), (48000, 2)]:
            with self.subTest(rate=rate, channels=channels), tempfile.TemporaryDirectory() as work:
                source = Path(work, "input sample.wav")
                output = Path(work, "output sample.pcm")
                samples = struct.pack("<hhhh", 0, 8192, 0, -8192) * (rate * channels // 4)
                with wave.open(str(source), "wb") as audio:
                    audio.setparams((channels, 2, rate, rate, "NONE", "not compressed"))
                    audio.writeframes(samples)

                subprocess.run(
                    [converter, source, output],
                    env={"PATH": "/usr/bin:/bin", "TMPDIR": work},
                    check=True,
                )
                pcm = output.read_bytes()
                self.assertEqual(len(pcm), 32000)
                self.assertFalse(pcm.startswith(b"RIFF"))
                if rate == 16000:
                    self.assertEqual(pcm, samples)


if __name__ == "__main__":
    unittest.main()
