# R28 moodboard — Frutiger Aero for 3DAW

For discussion with Jorik. Companion to [R28-frutiger-aero.md](R28-frutiger-aero.md); the same cards as
[R28-moodboard.html](R28-moodboard.html), which also shows our own renders, palette and CSS material studies.

**No copied images.** Every reference is a link to the original; nothing by other people is
downloaded or reproduced. The only pictures in the HTML are 3DAW's own renders
(`docs/alien-studio/shots/`) and swatches derived for this board.

## Where 3DAW is now (our renders)

- **Lagoon (now)** — [`01-alien-studio-lagoon.png`](../alien-studio/shots/01-alien-studio-lagoon.png) — One blue everywhere; all areas are the same pale glass, so nothing leads.
- **Daylight (now)** — [`06-mood-daylight.png`](../alien-studio/shots/06-mood-daylight.png) — Orbs and growth read well; small, low-contrast text on light glass.
- **Abyss (now)** — [`05-mood-abyss.png`](../alien-studio/shots/05-mood-abyss.png) — Closest to Dark Aero; needs an aurora and one key light.
- **Orbs (now)** — [`04-voice-tune-and-orbs.png`](../alien-studio/shots/04-voice-tune-and-orbs.png) — The strongest part; take them to D165 3D with a Fresnel rim and refraction.

## Palette (derived)

| Name | Hex |
|---|---|
| Sky high | `#bfe9ff` |
| Sky | `#3aa7e6` |
| Aqua | `#2fe6d6` |
| Deep water | `#0a6fae` |
| Abyss | `#053a63` |
| Well | `#03161f` |
| Grass | `#7ccf3a` |
| Leaf | `#86e05a` |
| Sun | `#ffd84a` |
| Coral (rec) | `#ff6b7a` |
| Rim white | `#ffffff` |
| Enamel (Greenhouse) | `#f3f7f2` |

## Glass & gel

_How light sits on and passes through a surface._

- **[Aqua (Mac OS X)](https://en.wikipedia.org/wiki/Aqua_(user_interface))** — Apple, 2001 · Wikipedia. Gel = opaque body, hot top highlight, glow pooled at the bottom; the default button pulsed.
- **[Windows Aero glass](https://en.wikipedia.org/wiki/Windows_Aero)** — Microsoft, Vista/7 · Wikipedia. Blur → tint → specular → rim + shadow. Glass that lets you peek, not decoration.
- **[Acrylic material recipe](https://learn.microsoft.com/en-us/windows/apps/design/style/acrylic)** — Microsoft Fluent docs. Adds an exclusion layer for legibility and fine noise; switched off in Battery Saver.
- **[Liquid Glass / Materials HIG](https://developer.apple.com/design/human-interface-guidelines/materials)** — Apple, 2025. 'Regular' glass adjusts blur and luminosity to protect text: our docked-area model.
- **[Aero icon vs 3D icon lighting](https://www.deviantart.com/alaxelc198/art/Frutiger-Aero-and-The-Upcoming-3D-Aesthetic-973399121)** — AlaxELC198 (DeviantArt). One soft area light = Aero. Use one key light for every orb and gel.
- **[Make Aero generators](https://makeaero.com)** — Visnalize · MIT. Parametric glossy buttons, orbs and glass windows to tune values against.
- **[frutiger-js primitives](https://github.com/biagio-scaglia/frutiger-js)** — biagio-scaglia · MIT. Glass / Gloss / Bevel / Glow / Reflection as separate layers, the same split as our shader.
- **[Shiny buttons: gel, wet, glass](https://www.oreilly.com/library/view/painting-the-web/9780596515096/ch05s02.html)** — Painting the Web (O'Reilly). The three kinds of gloss, told apart by how hard the reflection edge is.

## Water & bubbles

_Liquid inside and around the objects._

- **[Frutiger Aero, aquatic motifs](https://en.wikipedia.org/wiki/Frutiger_Aero)** — Wikipedia. Water, droplets, tropical fish: keep the droplets and bubbles, skip the clip-art fish.
- **[Frutiger Aero (album)](https://vivivulture.bandcamp.com/album/frutiger-aero)** — Vivi Vulture & L a z u l i _ y e l l o w, 2024. An aquarium in a 2004 waiting room: the mood of the Lagoon backdrop.
- **[Midnight Sun video](https://www.itsnicethat.com/articles/zara-larsson-gary-grimes-culture-column-210926)** — Zara Larsson · dir. Charlotte Rutherford · VFX S1m0nc3ll0. Big water globules over saturated grass; how a drop lands (D165 orb landing).
- **[TouchWiz Nature UX](https://en.wikipedia.org/wiki/TouchWiz)** — Samsung, 2012 · Wikipedia. Water ripple on touch, a cheap and lovely feedback for drops.
- **[Underwater & bubble wallpapers](https://makeaero.com)** — Make Aero (Visnalize). Bubble rim and caustic light as tunable parameters.

## Nature, sky & light

_The backdrop should be a place, not a gradient._

- **[Vista 'Aurora' wallpaper](https://windowswallpaper.miraheze.org/wiki/Img36_(Windows_Vista))** — Microsoft, 2006 · wallpaper wiki. Aurora over a green hill → the flare motif. Abyss mood = night aurora.
- **[Vista wallpaper photography](https://istartedsomething.com/20070203/interview-hamad-darwish/)** — Hamad Darwish (interview). Real photographed sky and coast under the glass: paint a real place.
- **[CARI: Frutiger Aero](https://cari.institute/aesthetics/frutiger-aero)** — Consumer Aesthetics Research Institute. Aurora, bokeh, macro grass, tertiary palette: the canonical motif list.
- **[XrossMediaBar](https://en.wikipedia.org/wiki/XrossMediaBar)** — Sony PSP/PS3 · Wikipedia. Background tint follows month and time of day: an ambient, living backdrop.
- **[Frutiger Aero × Solarpunk](https://www.figma.com/community/file/1191204094834470279/frutiger-aero-x-solarpunk)** — Figma Community file. Frutiger Eco direction: the closest match for the Greenhouse look.
- **[Frutiger rooms](https://blenderartists.org/t/frutiger-rooms/1652418)** — BespokeCube (Blender Artists). Aero light carried into stylised interiors; a guide for the Greenhouse.
- **[Waterloo exhibit](https://uwaterloo.ca/computer-museum/exhibits/frutiger-aero-future-2000s)** — University of Waterloo Computer Museum. Optimistic green future and rounded 'blobject' hardware.

## UI chrome

_Real interfaces: what each one does well._

- **[Windows 7 Peek / Snap](https://en.wikipedia.org/wiki/Windows_Aero)** — Microsoft, 2009. Glass earns its place when it shows you what is behind.
- **[Windows Media Center](https://en.wikipedia.org/wiki/Windows_Media_Center)** — Microsoft, 2007. Focused item grows; white on deep blue; horizontal flow. Browser idea.
- **[iTunes 7 Cover Flow](https://www.apple.com/newsroom/2006/09/12Apple-Announces-iTunes-7-with-Amazing-New-Features/)** — Apple, 2006. Objects on a reflective black table; orbs on the synth rack (D165).
- **[Wii Menu](https://en.wikipedia.org/wiki/Wii_Menu)** — Nintendo, 2006 · Wikipedia. Rounded white tiles, calm grid: Technozen for the preset browser.
- **[Windows Live Messenger 'Scenes'](https://en.wikipedia.org/wiki/Windows_Live_Messenger)** — Microsoft, 2009. Per-user backdrop: per-project or per-collaborator scene.
- **[Frutiger Aero Player](https://dribbble.com/shots/21911260--Frutiger-Aero-Player)** — LCOOOOD (Dribbble). Modern layout with Aero chrome on top: the balance we want.
- **[macOS apps restyled as Aero](https://showcase.fmk.utb.cz/en/digital-design/frutiger-aero/)** — Samuel Bugeľ, FMK UTB. Dense utility UIs (activity monitor, dictaphone) made Aero and still usable.
- **[7.css](https://github.com/khang-nd/7.css)** — khang-nd · MIT. Faithful Win7 control metrics for reference.
- **[Aero Dock](https://github.com/TheAgencyMGE/aero-dock)** — TheAgencyMGE · MIT. Ocean/Forest/Aurora/Night themes plus reduced-motion support: the theme-family model.
- **[AeroThemePlasma](https://gitdab.com/Cynosphere/aerothemeplasma)** — KDE Plasma 6 · AGPLv3. Full desktop: blur, colourisation, Peek, sounds, all in one system.
- **[State Machine: Frutiger Aero](https://rekkerd.org/cradle-releases-state-machine-frutiger-aero/)** — Cradle, 2026. A synth themed on Aero: proof the brief also works as sound.

## Type & colour

_Humanist, open, readable._

- **[Segoe UI vs Frutiger Next](https://www.tomshardware.com/news/vista-segoe-font,1932.html)** — Tom's Hardware, 2006. The house face was a Frutiger-like humanist sans; pick an open-licence equivalent.
- **[daisyUI trend: Frutiger Aero](https://trends.daisyui.com/trend/frutiger-aero/)** — daisyUI. Sky, grass, aqua, white, sun; radius 1–2 rem; Nunito Sans / Varela Round / Quicksand.
- **[Glassmorphism usability](https://www.nngroup.com/articles/glassmorphism/)** — Nielsen Norman Group. Low translucency kills contrast: control what is behind text, offer reduce-transparency.
- **[Fonts we can ship](../alien-studio/research.md)** — 3DAW alien-studio research §4. Our already-vetted open fonts list.

## Motion & sound

_Buoyant, slow, switchable; glassy sound._

- **[The sound of Vista](https://rcpmag.com/articles/2006/11/10/the-sound-of-vista.aspx)** — Redmond Mag, 2006. Softer, cleaner sounds to match the theme: UI sound as material.
- **['Two ascending glassy melodies'](https://cdm.link/2006/11/10/the-hills-are-alive-with-the-sound-of-vista/)** — CDM, 2006. A rising two-note glassy motif for orb pop and confirm.
- **[Wii channel music](https://www.vice.com/en/article/replaying-the-pretty-synthwave-tunes-of-the-wii-channels)** — Vice. Gentle looping menu music; optional ambience in Alien Studio.
- **[Frutiger Aero (album)](https://mrtylerlarson.bandcamp.com/album/frutiger-aero)** — Mr. Tyler Larson, 2025. 'System music': glossy pads. A preset-pack brief for Specimen.
- **[Aqua Genie & pulse](https://en.wikipedia.org/wiki/Aqua_(user_interface))** — Wikipedia. Motion that carries meaning (the default pulses), not idle wiggle.
- **[Mine (music video)](https://www.promonews.tv/videos/2024/11/25/audrey-nuna-mine-zac-dov-wiesel/89183)** — Audrey Nuna · dir. Zac Dov Wiesel. Glossy dreamlike motion: reference for an orb's 'breathing'.

## Today's artists & communities

_Who is making it now: credit them, link to them, don't copy them._

- **[CARI team](https://www.cari.institute/team)** — Evan Collins, Sofi Xian, Froyo Tam. Named the style; precise taxonomy keeps our brief honest.
- **[Frutiger Aero Archive](https://frutigeraeroarchive.org)** — Daniele63. Primary 2004–13 sources instead of AI pastiche.
- **[r/FrutigerAero](https://www.reddit.com/r/FrutigerAero)** — community · Artist of the Month. Where current Aero artists show work (e.g. Aurio, Liam, Acaribun).
- **[Aurio, Artist of the Month Feb 2025](https://www.reddit.com/r/FrutigerAero/comments/1ilvwsc/frutiger_aero_artist_of_the_month_february_2025)** — r/FrutigerAero. Vector outline + airbrush depth: a cheap icon method.
- **[Cosmos: Sequence Frutiger Aero](https://www.cosmos.so/sequence/frutiger-aero)** — Cosmos, 2026. A curated contemporary collection to browse together.
- **[Gen Z's make-believe nostalgia](https://www.youtube.com/watch?v=9P7H87sdV7k)** — J.J. McCullough (YouTube). Sceptical counterpoint: keep it useful, not nostalgic.
- **[AeroMedia pack](https://onnoff.itch.io/aero-media)** — On N Off (itch.io) · CC BY 4.0. Shapes and icons under an open licence; the one set we could legally use (with credit).
- **[Creative Bloq on the resurgence](https://www.creativebloq.com/news/frutiger-aero-aesthetic-resurgance)** — Natalie Fear, 2024. Press overview of revival creators.

## Questions for Jorik

1. Lagoon backdrop: painted *place* (sky → grass bank → water line) or keep it abstract?
2. Greenhouse = Frutiger Eco (white enamel, glass panes, moss, water channels)?
3. Glass only on floating things, tinted (no blur) on docked areas?
4. Gel only on press targets; Play green, Record coral?
5. Glassy UI sounds (orb pop, gel tick): yes or no, and default on or off?
6. Any reference here you want shown inline? (needs your approval and the owner's licence)
