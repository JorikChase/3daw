# Devices and analysis tools

[← Guide](README.md)

Devices are the effects and tools on a track. They sit in the **device rack** below the
arrangement and process the track's sound from left to right.

![EQ, Compressor and Reverb on the Chords track](shots/06-devices.png)

## Adding a device

1. Click a track's name to select it. The rack shows that track's devices.
2. Press **Shift+Space**, type the device's name (`eq`, `comp`, `reverb` …), press **Return**.

Other ways: drag a device from the palette or the **Browser** onto a track; double-click it in
the Browser; **+ EQ** / **+ Shaper** in the rack; right-click an empty part of the rack.

Each device has an on/off dot in its tab. Device names in the rack's tab row select which one
you look at.

## The built-in devices

| Device | What it does |
|---|---|
| **EQ** | A precise equalizer with a spectrum analyzer behind the curve. Drag a band's dot to change it; up to 24 bands. |
| **Compressor** | Controls dynamics; can listen to another track (sidechain) and also expand. |
| **Limiter** | A brick wall at the end of a chain, with true-peak style ceiling. |
| **Multiband** | A compressor in three frequency bands. |
| **Saturator** | Warmth and drive, four curve types. |
| **Delay** | Echoes in time with the song (or in ms), ping-pong, filtered feedback. |
| **Reverb** | Space, character, distance, decay colour, freeze. |
| **Tune** | Pitch correction from gentle to the hard-tuned sound: key, scale, speed, formant. |
| **Shaper** | Draws volume, pan, filter, time, width, drive, crush, pitch and more as tempo-synced shapes. Each module is also a separate palette entry (`Shaper: Pan` …). It also works as a lane on a track. |
| **Sound-goodizer** | One knob that makes things louder and fuller (multiband + saturation + limiter). |

The bigger tools (EQ, Compressor, Limiter, Multiband, Reverb, Tune, Shaper) can also open in a
full-size **Tool editor** area: the rack then shows a short summary card.

## Analysis tools

These pass the sound through unchanged and show what is in it. Add them like any device
(they are under *Devices & Plugins* in Shift+Space):

| Tool | Shows |
|---|---|
| **Spectrum** | Frequency content, as a curve and as a scrolling spectrogram (mid, side, left, right). |
| **Loudness** | LUFS: momentary, short-term, integrated, and range. |
| **Vectorscope** | The stereo image as a dot cloud. |
| **Correlation** | Whether left and right are in phase, with history. |
| **Stereo Width** | Width and balance, per band. |

Put one on the **Main** track to watch the whole mix.

For plugins (VST3, AU, CLAP), see [Plugins](07-plugins.md).
