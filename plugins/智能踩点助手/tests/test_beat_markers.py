from fractions import Fraction
from pathlib import Path
import unittest
from unittest.mock import patch

from autobeat import analysis
from autobeat.music import deduplicate_downbeats
from autobeat.resolve import (
    ClipRef, COLOR_NAMES, DEFAULT_COLORS, SECTION_COLORS, color_by_section, nodes_by_frame, planned_markers,
)


def node(time, kind="downbeat", manual=False):
    return {"time": time, "kind": kind, "strength": 1.0, "manual": manual}


def clip_reference():
    return ClipRef(None, 1, "", "", "", "", 0, 0, 0, 0, 250, 0, 10, 1799, Fraction(25), 0)


class BeatMarkersTest(unittest.TestCase):
    def test_aeronaut_intro_keeps_downbeat_on_the_bar_grid(self):
        nodes = [node(0.42), node(0.64), node(0.88, "beat"), node(2.28),
                 node(2.28, "turn"), node(4.12), node(5.96)]
        cleaned = deduplicate_downbeats(nodes, 130.4347826086954, 4)
        self.assertEqual(cleaned, [nodes[0], *nodes[2:]])
        self.assertEqual(deduplicate_downbeats(cleaned, 130.4347826086954, 4), cleaned)

    def test_grid_can_favor_later_hit_and_drops_only_its_rivals(self):
        nodes = [node(0), node(1.77), node(1.77, "turn"), node(2.0),
                 node(2.0, "turn"), node(2.5, "beat"), node(4)]
        self.assertEqual(deduplicate_downbeats(nodes, 120, 4), [nodes[0], *nodes[3:]])

    def test_keeps_manual_and_well_separated_markers(self):
        nodes = [node(0), node(0.1, "downbeat", manual=True), node(0.3), node(0.58)]
        self.assertEqual(deduplicate_downbeats(nodes, 180, 2), nodes)

    def test_each_kind_has_its_own_default_color(self):
        ref = clip_reference()
        kinds = ("downbeat", "beat", "turn", "kick", "transient")
        marks = planned_markers(ref, [node(i / 2, kind) for i, kind in enumerate(kinds)], DEFAULT_COLORS)
        self.assertEqual([m.color for m in marks.values()], ["Red", "Blue", "Yellow", "Cyan", "Fuchsia"])

    def test_sections_color_every_kind_and_keep_hidden_turns_as_boundaries(self):
        ref = clip_reference()
        visible = [node(0.42), node(0.88, "beat"), node(2.28, "kick"),
                   node(3.20, "transient"), node(4.12), node(5.0, "beat")]
        source = visible + [node(2.28, "turn"), node(4.12, "turn")]
        colored = color_by_section(ref, nodes_by_frame(ref, visible), source, 0)
        expected = ["Blue", "Blue", "Yellow", "Yellow", "Purple", "Purple"]
        self.assertEqual([n["color"] for n in colored], expected)
        marks = planned_markers(ref, colored, DEFAULT_COLORS)
        self.assertEqual([m.color for m in marks.values()], expected)
        self.assertEqual([m.custom.rsplit(":", 1)[1] for m in marks.values()], [n["kind"] for n in visible])

    def test_section_boundary_uses_shifted_marker_frame(self):
        ref = clip_reference()
        nodes = [node(0, "turn"), node(2.20, "turn")]
        visible = [node(time) for time in (1.00, 2.23, 2.24, 3.0)]
        colored = color_by_section(ref, nodes_by_frame(ref, visible), nodes, 0.04)
        self.assertEqual([n["color"] for n in colored], ["Yellow", "Purple", "Purple"])

    def test_section_palette_uses_only_supported_distinct_colors(self):
        self.assertEqual(set(SECTION_COLORS), set(COLOR_NAMES))
        self.assertEqual(len(SECTION_COLORS), len(set(SECTION_COLORS)))

    def test_quick_mode_deduplicates_cached_results_and_skips_music_model(self):
        cached = {"bpm": 130.4347826086954, "beats_per_bar": 4, "model_beats": 3,
                  "nodes": [node(0.42), node(0.64), node(2.28)]}
        with (patch.object(analysis, "cache_dir", return_value=Path(".")),
              patch.object(analysis, "decode", return_value=(Path("audio.wav"), Path("waveform.npz"))),
              patch.object(analysis, "analyze", return_value=cached),
              patch.object(analysis, "music_catalog") as catalog,
              patch.object(analysis, "verify_source"),
              patch.object(analysis, "evict")):
            result = analysis.run({"path": "source.aac"}, "quick")
        catalog.assert_not_called()
        self.assertEqual(result["catalog_status"], "quick")
        self.assertEqual(result["model_beats"], 2)
        self.assertEqual([event["time"] for event in result["nodes"]], [0.42, 2.28])


if __name__ == "__main__":
    unittest.main()
