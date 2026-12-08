# Opening and exporting: projects, Ableton sets, AAF, audio, MIDI

[← Guide](README.md)

## Desktop: everything goes through Shift+Space

The desktop app has no File menu yet. Press **Shift+Space**, type the command and the path, and
press **Return**. 3DAW recognises the file type from the path and puts the right command first.
`~` means your home folder.

![Typing a path in the command palette](shots/08-palette-als.png)

| To… | Type | Command it runs |
|---|---|---|
| Open a 3DAW project | `open ~/Music/Song.3daw` | Open project |
| Save | `save` | Save project |
| Save somewhere else / name it | `save as ~/Music/New Song.3daw` | Save project as |
| Start a new song | `new` | New project |
| Open an Ableton Live set | `als ~/Music/My Set Project/My Set.als` | Import Ableton set (.als) |
| Write an Ableton Live set | `export ~/Desktop/Mix.als` | Export Ableton set (.als) |
| Open a Pro Tools AAF | `aaf ~/Desktop/Session.aaf` | Import AAF (Pro Tools, .aaf) |
| Write an AAF with the audio inside | `export ~/Desktop/Session.aaf` | Export AAF with audio |
| Write an AAF that points to the audio files | `export linked ~/Desktop/Session.aaf` | Export AAF linked to media |
| Bring in audio | `import ~/Samples/kick.wav` | Import audio |
| Render the song | `render ~/Desktop/Mix.wav` | Render song to |
| MIDI in / out | `~/x.mid`, `export ~/x.mid`, `export clip ~/x.mid` | Import MIDI file / Export song as MIDI / Export MIDI clip |

**Dragging works too:** drop `.als`, `.aaf`, `.mid` or audio files onto the window. Audio becomes
a clip where you drop it; dropping below the last track makes a new track.

### What happens with an Ableton set or an AAF

- Opening one makes a **new 3DAW project** (`<name>.3daw`) next to the current one. The original
  file is never changed.
- After an export the status line says what was written and how many things could not be
  (*"Wrote …: N tracks … N things not exported (see log)"*). The log lists them.
- **Ableton sets:** tracks, clips, tempo, samples and the mixer come across. Writing back to
  `.als` is tested by reading our own files again, but not yet by opening them in Live, so
  please tell Jorik what Live says when you open one.
- **AAF (Pro Tools):** audio tracks, clips, their positions and fades come across. Plugins,
  sends, groups, MIDI tracks, automation, warping and mute/solo do not (the export lists them).

### Sounds from online libraries

When a song uses sounds from the online libraries, rendering also writes `CREDITS.txt` next to
the WAV, with each sound's author and licence, and warns about sounds that need credit or are
non-commercial.

## Web

The web version has buttons instead: **Open…**, **Open folder…** (an Ableton set with its
`Samples/`), **Save** (a `.3daw.zip` download) and **Export WAV**. AAF, `.als` export and MIDI
export are desktop-only. See [The web version](10-web-version.md).

A web `.3daw.zip` unzips into a project folder that the desktop app opens:
`open ~/Downloads/Song.3daw`.
