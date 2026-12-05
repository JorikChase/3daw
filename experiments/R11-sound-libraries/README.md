# R11 — royalty-free sound libraries (experiment)

Stdlib-only Python CLI that models the proposed 3DAW sound-source plugin interface
(`Source.search() -> [Sound]`, each `Sound` carrying a normalised `Licence`) and the D34 credits file.
Report: `docs/research/R11-sound-libraries.md`.

```
python3 -I sounds.py search "kick drum" -n 10            # Freesound (if key) + Openverse
python3 -I sounds.py search "rain" --commercial           # only licences allowing commercial use + modification
python3 -I sounds.py search "piano" --music               # also Jamendo songs via Openverse
python3 -I sounds.py fetch 1 6                            # cache previews + sidecar licence record in cache/
python3 -I sounds.py credits 1 2 6 --title "My song"      # out/CREDITS.md + CREDITS.json, warnings on stderr
```

Freesound needs `FREESOUND_API_KEY` in the environment (apply at https://freesound.org/apiv2/apply/,
use the "client secret / API key" value). The key is sent in the `Authorization: Token …` header,
never in a URL. Without it the Freesound source is skipped with a message and only Openverse
(no key; anonymous limit 100/min, 1000/day) is searched — which still reaches Freesound content,
because Openverse indexes ~590k Freesound sounds plus Wikimedia audio and Jamendo.

Result of the 2026-12-05 run (no Freesound key present → Openverse only): `out/run-2026-12-05.txt`,
`out/CREDITS.md`. `cache/` is git-ignored.
