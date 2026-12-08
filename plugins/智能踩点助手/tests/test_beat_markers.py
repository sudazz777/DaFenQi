from fractions import Fraction
from pathlib import Path
import unittest
from unittest.mock import patch

from autobeat import analysis
from autobeat.music import deduplicate_downbeats
from autobeat.resolve import (
    ClipRef, DEFAULT_COLORS, Marker, NOTE, TAG, planned_markers,
)


def node(time, kind="downbeat", manual=False):
    return {"time": time, "kind": kind, "strength": 1.0, "manual": manual}


def clip_reference():
    return ClipRef(None, 1, "", "", "", "", 0, 0, 0, 0, 250, 0, 10, 1799, Fraction(25), 0)


class BeatMarkersTest(unittest.TestCase):
    def test_aeronaut_intro_keeps_downbeat_on_the_bar_grid(self):
        nodes = [node(0.42), node(0.64), node(0.88, "beat"), node(2.28),
                 node(4.12), node(5.96)]
        cleaned = deduplicate_downbeats(nodes, 130.4347826086954, 4)
        self.assertEqual(cleaned, [nodes[0], *nodes[2:]])
        self.assertEqual(deduplicate_downbeats(cleaned, 130.4347826086954, 4), cleaned)

    def test_grid_can_favor_later_hit_and_drops_only_its_rivals(self):
        nodes = [node(0), node(1.77), node(2.0), node(2.5, "beat"), node(4)]
        self.assertEqual(deduplicate_downbeats(nodes, 120, 4), [nodes[0], *nodes[2:]])

    def test_keeps_manual_and_well_separated_markers(self):
        nodes = [node(0), node(0.1, "downbeat", manual=True), node(0.3), node(0.58)]
        self.assertEqual(deduplicate_downbeats(nodes, 180, 2), nodes)

    def test_each_kind_has_its_own_default_color(self):
        ref = clip_reference()
        marks = planned_markers(ref, [node(0), node(0.5, "beat")], DEFAULT_COLORS)
        self.assertEqual([m.color for m in marks.values()], ["Red", "Blue"])

    def test_previous_marker_types_can_still_be_updated_or_cleared(self):
        for kind in ("turn", "kick", "transient"):
            legacy = Marker("Yellow", kind, NOTE, 1, f"{TAG}:12:{kind}")
            self.assertTrue(legacy.owned(12))
            self.assertEqual(planned_markers(clip_reference(), [node(0.5, kind)], DEFAULT_COLORS), {})

    def test_quick_mode_strength_distinguishes_quiet_beats(self):
        import numpy as np

        samples = np.ones((2000, 2), dtype=np.float32)
        samples[380:580] *= 0.05
        _, nodes = analysis.build_nodes([0, 0.5, 1], [0], samples, 1000)
        self.assertEqual([event["kind"] for event in nodes], ["downbeat", "beat", "beat"])
        self.assertLess(nodes[1]["strength"], 0.1)
        self.assertEqual(nodes[2]["strength"], 1.0)

    def test_quick_mode_deduplicates_cached_results(self):
        cached = {"bpm": 130.4347826086954, "beats_per_bar": 4, "model_beats": 3,
                  "nodes": [node(0.42), node(0.64), node(2.28)]}
        with (patch.object(analysis, "cache_dir", return_value=Path(".")),
              patch.object(analysis, "decode", return_value=(Path("audio.wav"), Path("waveform.npz"))),
              patch.object(analysis, "analyze", return_value=cached),
              patch.object(analysis, "verify_source"),
              patch.object(analysis, "evict")):
            result = analysis.run({"path": "source.aac"}, "quick")
        self.assertEqual(result["model_beats"], 2)
        self.assertEqual([event["time"] for event in result["nodes"]], [0.42, 2.28])


if __name__ == "__main__":
    unittest.main()
