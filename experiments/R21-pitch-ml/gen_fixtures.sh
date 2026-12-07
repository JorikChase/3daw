#!/bin/sh
# Local, licence-free voice material: macOS text-to-speech rendered on this machine.
# Speech voices give natural prosody (glides, creak, consonants); "Cellos"/"Good News" sing a
# fixed melody. No ground truth: used for detector agreement and listening, not for accuracy.
set -e
cd "$(dirname "$0")"
mkdir -p fixtures
T="Every morning the river carries a quiet song down to the sea, and nobody remembers who wrote it."
mk() { say -v "$1" -o "fixtures/$2.aiff" "$T" && afconvert -f WAVE -d LEI16@48000 -c 1 "fixtures/$2.aiff" "fixtures/$2.wav" && rm "fixtures/$2.aiff"; }
mk Samantha speech_f
mk Daniel speech_m
mk Fred speech_fred
mk Cellos sung_cellos
mk "Good News" sung_goodnews
ls -l fixtures
