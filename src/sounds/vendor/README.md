# Vendored: stb_vorbis

- `stb_vorbis.c` v1.25, Sean Barrett, from https://github.com/nothings/stb at commit
  `033efa1bcb750136ac98e997d53833b758e0089b`, unmodified (sha256
  `97a8febc738e6a29fafc8d8bc557c7f17ad3db7ba6544485f59395cc6008b764`).
- Licence: public domain or MIT (the file's own footer; either may be chosen). AGPL-compatible.
- Used by `src/sounds/vorbis.zig` to decode Ogg Vorbis previews and downloads (Openverse and
  Freesound serve `.ogg`, which AudioToolbox cannot read). Compiled by `src/sounds/build_part.zig`
  with `STB_VORBIS_NO_STDIO` (memory input only).
