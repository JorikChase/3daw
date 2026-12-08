#!/usr/bin/env python3
"""Builds design/concepts/R19-fl-workspace.html from the template and R19-fl-studio.json (the R19
research preset, kept here as board data; the shipped preset is design/presets/patterns-playlist.zon).
Self-contained output (no external assets). Run: python3 design/concepts/src/build_r19.py"""
import json, pathlib
HERE = pathlib.Path(__file__).resolve().parent
ROOT = HERE.parents[1]
preset = json.loads((HERE / "R19-fl-studio.json").read_text())
html = (HERE / "R19-board.template.html").read_text().replace("__PRESET__", json.dumps(preset).replace("</", "<\\/"))
(HERE.parent / "R19-fl-workspace.html").write_text(html)
print("wrote", HERE.parent / "R19-fl-workspace.html")
