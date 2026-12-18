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

## Built: D187 glass in 3DAW (2026-12-18)

- **Default look: list menu** — [`d187-default-menu.jpg`](../showcase/aero-glass/d187-default-menu.jpg) — Clear body, Brutal edge (1 pt border, hard offset shadow); soft backings keep each label at 4.5:1 over the clips. 0.18 ms.
- **Alien Studio: list menu** — [`d187-aero-menu.jpg`](../showcase/aero-glass/d187-aero-menu.jpg) — The same Clear body with the Aero sky edge: sky tint, lit rim, gloss, soft shadow. 0.23 ms.
- **Default look: radial menu** — [`d187-default-radial.jpg`](../showcase/aero-glass/d187-default-radial.jpg) — Ten Clear pills in one glass run (one backdrop copy): 0.02 ms per pill. The hot item stays solid.
- **Alien Studio: radial menu** — [`d187-aero-radial.jpg`](../showcase/aero-glass/d187-aero-radial.jpg) — Aero sky capsules over the clips.
- **3die: radial menu** — [`d187-3die-radial.jpg`](../showcase/aero-glass/d187-3die-radial.jpg) — Other looks use the Brutal edge.
- **Default look: ⌘K palette** — [`d187-default-palette.jpg`](../showcase/aero-glass/d187-default-palette.jpg) — 0.40 ms at 2× on the M1 (budget 0.5 ms).
- **Alien Studio: ⌘K palette** — [`d187-aero-palette.jpg`](../showcase/aero-glass/d187-aero-palette.jpg) — 0.46 ms.
- **3die: ⌘K palette** — [`d187-3die-palette.jpg`](../showcase/aero-glass/d187-3die-palette.jpg) — 0.40 ms.
- **Default look: ⌘⇧R render dialog** — [`d187-default-render.jpg`](../showcase/aero-glass/d187-default-render.jpg) — The largest floating surface: 0.78 ms, over the 0.5 ms budget (cost grows with area).
- **Floating area** — [`d187-default-float.jpg`](../showcase/aero-glass/d187-default-float.jpg) — The float's frame is glass; the editor inside keeps its own opaque wells. 0.49 ms.
- **Settings ▸ Glass ▸ Solid panels** — [`d187-glass-off.jpg`](../showcase/aero-glass/d187-glass-off.jpg) — Also what Reduce Transparency gives: the old solid surfaces, no glass instance, 0.000 ms.

## Now / prototypes (R28b, our renders)

- **All four over the arrangement** — [`all-four.jpg`](../showcase/aero-glass/all-four.jpg) — Frost, Clear + dispersion, Aero sky, Brutal: same content, same busy clips behind.
- **Frost** — [`frost.jpg`](../showcase/aero-glass/frost.jpg) — σ 14 pt, adaptive dark veil, strong lit rim, mild lens. The 'regular' glass: safest for text.
- **Clear + dispersion** — [`clear.jpg`](../showcase/aero-glass/clear.jpg) — Almost no frost, strong edge lens with RGB split. Beautiful as an object; text needs the veil.
- **Aero sky** — [`sky.jpg`](../showcase/aero-glass/sky.jpg) — Light glass, sky → aqua tint, soft gloss and bottom glow, dark text. Aero made calm.
- **Brutal glass** — [`brutal.jpg`](../showcase/aero-glass/brutal.jpg) — Flat frost, hard 1 pt border, hard offset shadow, grain, square corners. Fits D169.
- **Reduce Transparency** — [`opaque.jpg`](../showcase/aero-glass/opaque.jpg) — The fallback: opaque surface, rim and shadow kept.
- **Moving (frame strip)** — [`move-strip.jpg`](../showcase/aero-glass/move-strip.jpg) — Frost pane gliding across clips: the lens and dispersion follow what is underneath.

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

## Successor aesthetics

_Where Aero went after 2013. CARI has no pages for most subgenre names; community sources are marked as such._

- **[Neo-Y2K](https://cari.institute/aesthetics/neo-y2k)** — CARI. CARI's closest real successor entry: late-2010s Y2K revival, saturated colour, Metalheart forms converging.
- **[Metalheart](https://cari.institute/aesthetics/metalheart)** — CARI. Darker chrome-and-depth sibling (c. 1998–2004): a reference for a Dark Aero / Abyss variant.
- **[Subgenres: Eco, Dark Aero, Technozen…](https://chrislemke.github.io/website_designs/examples/Frutiger_Aero.html)** — unattributed reference page · community. Lists Frutiger Eco, Dark Aero (glossy black, neon accents), Technozen, Four Colors. Not CARI: treat names as fan taxonomy.
- **[Frutiger Aero and its sub-genres](https://gurlworld.com/frutiger-aero-the-iconic-2000s-tech-and-corporation-aesthetic-and-its-sub-genres/)** — Nataly Ornelas, G.URL, 2024 · community blog. Eco, Helvetica Aqua Aero, Floral Metro; notes Cybercore is the style most confused with Aero.
- **[Liquid Glass as Aero's return](https://t3n.de/news/apple-frutiger-aero-gen-z-design-2000er-liquid-glass-1601885/)** — Nils Bolder, t3n, 2025. Press reads Liquid Glass as a Frutiger Aero echo: gloss, blurred depth, round corners.
- **[From Aqua and Aero to Liquid Glass](https://mezha.ua/en/articles/vid-aqua-ta-aero-do-liquid-glass-chomu-apple-povertayetsya-do-sklyanogo-interfeysu-302604/)** — Taras Mishchenko, Mezha, 2025. Aqua → Vista → Liquid Glass lineage; warns blur costs legibility and speed.
- **[Liquid Glass makes me miss Aero Glass](https://www.windowscentral.com/apple/apple-liquid-glass-wwdc-sorry-imitation-of-windows-vista-aero)** — Windows Central, 2025. The 'Vista returns' framing in the Windows press (headline-level source).

## Modern & liquid glass

_Apple Liquid Glass, Fluent materials, glassmorphism, and the legibility critiques that followed._

- **[Liquid Glass announced](https://www.apple.com/newsroom/2025/06/apple-introduces-a-delightful-and-elegant-new-software-design/)** — Apple Newsroom, Jun 2025. Reflects and refracts its surroundings, takes colour from content, adapts light/dark, specular highlights on motion.
- **[Meet Liquid Glass (WWDC25 219)](https://developer.apple.com/videos/play/wwdc2025/219/)** — Apple, 2025. Lensing bends light; Regular adapts, Clear needs a dimming layer; shadows deepen as glass grows.
- **[Get to know the new design system (WWDC25 356)](https://developer.apple.com/videos/play/wwdc2025/356/)** — Apple, 2025. Glass is a functional layer floating above content; concentric radii = parent radius − padding.
- **[Applying Liquid Glass to custom views](https://developer.apple.com/documentation/SwiftUI/Applying-Liquid-Glass-to-custom-views)** — Apple Developer, 2025. Group glass in one container for speed and morphing; limit glass effects on screen.
- **[Glass (.regular / .clear / .identity)](https://developer.apple.com/documentation/swiftui/glass)** — Apple Developer, 2025. Three variants plus tint and interactive modifiers: the shape of our look tokens.
- **[Adopting Liquid Glass](https://developer.apple.com/documentation/technologyoverviews/adopting-liquid-glass)** — Apple Developer, 2025. Sparingly, on key functional elements only; never glass on glass; test reduced transparency/motion.
- **[HIG: Color (Liquid Glass)](https://developer.apple.com/design/human-interface-guidelines/color)** — Apple, 2025. Glass has no colour of its own; tint only primary actions; small labels go monochrome.
- **[iOS 26.1 Clear / Tinted toggle](https://www.macrumors.com/2025/10/20/ios-26-1-liquid-glass-toggle/)** — Juli Clover, MacRumors, Oct 2025. Tinted raises opacity and contrast system-wide: users want a glass-strength choice.
- **[Mica material](https://learn.microsoft.com/en-us/windows/apps/design/style/mica)** — Microsoft Learn. Samples the wallpaper once, opaque; solid fallback on battery saver or transparency off. Our docked-area model.
- **[Fluent 2: Material](https://fluent2.microsoft.design/material)** — Microsoft. Mica = base, Acrylic = transient menus and popovers, Smoke = dimming under modals.
- **[System backdrops](https://learn.microsoft.com/en-us/windows/apps/develop/ui/system-backdrops)** — Microsoft Learn. TintColor, TintOpacity, LuminosityOpacity, FallbackColor: the parameter set for our pane tokens.
- **[Glassmorphism in user interfaces](https://hype4.academy/articles/design/glassmorphism-in-user-interfaces)** — Michał Malewicz, Hype4, c. 2020. Where the glassmorphism name comes from.
- **[backdrop-filter](https://developer.mozilla.org/en-US/docs/Web/CSS/backdrop-filter)** — MDN. The CSS primitive behind glassmorphism (Baseline 2024); blur only, no lensing.
- **[Glassmorphism meets accessibility](https://axesslab.com/glassmorphism-meets-accessibility-can-frosted-glass-be-inclusive/)** — Nicko Syropoulos, Axess Lab, 2025. Blur alone is not enough: a semi-opaque layer behind text, honour reduced transparency.
- **[Moving beyond flat design](https://smashingmagazine.com/2026/12/moving-beyond-flat-design-interactive-experiences)** — Soumyo Chaki, Smashing Magazine, Dec 2026. Glass only sparingly; keep controls and text stable whatever the background does.
- **[Liquid Glass: mixed reviews](https://techcrunch.com/2025/06/10/love-it-or-hate-it-apples-new-liquid-glass-design-is-getting-mixed-reviews)** — Sarah Perez, TechCrunch, Jun 2025. Beta 1: unreadable notifications on bright wallpapers; too little blur in Control Center.
- **[iOS 26 beta 2 fixes Control Center](https://www.macrumors.com/2025/06/23/ios-26-b2-control-center/)** — Juli Clover, MacRumors, Jun 2025. Apple's first fix: more opacity behind controls.
- **[Clear/Tinted setting is a win](https://9to5mac.com/2025/10/21/ios-26-1s-new-liquid-glass-setting-is-a-win-for-apple-and-users-alike/)** — Ryan Christoffel, 9to5Mac, Oct 2025. A user-facing glass-opacity preference as precedent.
- **[Soaping up Liquid Glass](https://sixcolors.com/post/2025/11/soaping-up-liquid-glass-less-transparency-more-contrast/)** — Glenn Fleishman, Six Colors, Nov 2025. Tinted changes little; Reduce Transparency and Increase Contrast are the real fixes.

## Glass makers now

_Designers and developers doing clean modern liquid glass today. Credit and link; nothing copied._

- **[Liquid Glass in the browser](https://kube.io/blog/liquid-glass-css-svg/)** — Chris Feijoo (Kube), 2025. Snell refraction over a convex-squircle bezel baked into a displacement map, plus a rim specular.
- **[liquid-glass](https://github.com/shuding/liquid-glass)** — Shu Ding · MIT. Rounded-rect SDF + smoothstep edge into an SVG displacement filter: the minimal recipe.
- **[liquid-glass-react](https://github.com/rdev/liquid-glass-react)** — Max Rovensky. Displacement, blur, saturation, chromatic aberration and 'elasticity' as props.
- **[liquid-glass-react demo](https://liquid-glass.maxrovensky.com)** — Max Rovensky. Sliders for refraction, blur and aberration: tune strengths by eye.
- **[liquidGL](https://github.com/naughtyduk/liquidGL)** — NaughtyDuk (Edgar Pérez, Abhinav Robinson). WebGL lens over live page content; blue disperses further than red, strongest at the bevel.
- **[Infinite liquid glass grid (WebGPU/TSL)](https://tympanus.net/codrops/2026/09/08/building-an-infinite-liquid-glass-grid-with-three-js-webgpu-and-tsl/)** — Filip Kantedal / Shader studio, Codrops, 2026. Single-pass SDF bevel, refraction, per-channel dispersion and Schlick Fresnel rim in WebGPU.
- **[liquid-glass-studio](https://github.com/iyinchao/liquid-glass-studio)** — iyinchao. Smooth-min merged SDF shapes, dispersion, Fresnel and glare angle; a parameter playground.
- **[Codrops demos: glass](https://tympanus.net/codrops/demos/?tag=glass)** — Codrops (Hans Chiu, BL/S, Yong Su, Felix Turner…). A curated, credited index of current glass and refraction demos.
- **[Fluid Glass](https://chiuhans111.github.io/fluidglass/)** — Hans Chiu, 2025. Fluid glass over a clock: motion inside glass without moving the UI.
- **[Figma Glass out of beta](https://forum.figma.com/product-updates-3/glass-is-officially-out-of-beta-50185)** — Figma, Jan 2026. Glass on any shape or text, an edge-light ('splay') control, bound to design variables.
- **[Liquid Glass music player](https://dribbble.com/jurgenploeger)** — Jurgen Ploeger (Dribbble). A music-adjacent liquid glass concept: the closest genre neighbour we found.
- **[Car Thing with a Liquid Glass UI](https://www.yankodesign.com/?p=568483)** — concept by Bukvity Lorisz · Yanko Design, 2025. Glass screen as an accent over physical knobs: glass for display, matte for control.

## Techniques

_Real-time blur, lensing, dispersion, rim light and legibility: the sources behind R28b._

- **[Bandwidth-efficient rendering (dual filter)](https://community.arm.com/cfs-file/__key/communityserver-blogs-components-weblogfiles/00-00-00-20-66/siggraph2015_2D00_mmg_2D00_marius_2D00_notes.pdf)** — Marius Bjørge, ARM, SIGGRAPH 2015. Dual-Kawase: 4 down + 4 up passes ≈ 97×97 blur at 7 % of a Gaussian's bandwidth.
- **[Gaussian blur with linear sampling](https://www.rastergrid.com/blog/2010/09/efficient-gaussian-blur-with-linear-sampling/)** — Daniel Rákos, rastergrid, 2010. 9 taps in 5 bilinear fetches; exactly the weights in our glass.wgsl blur.
- **[Next-gen post processing (CoD: AW)](https://www.iryoku.com/next-generation-post-processing-in-call-of-duty-advanced-warfare/)** — Jorge Jimenez, SIGGRAPH 2014. Mip-pyramid blur with tent upsampling; also the noise we use to rotate frost taps.
- **[KWin dual-Kawase blur](https://phabricator.kde.org/D9848)** — Alex Nemeth, KDE, 2018. A desktop compositor's strong, cheap blur: proof for wide frost in a UI.
- **[Schlick's approximation](https://en.wikipedia.org/wiki/Schlick%27s_approximation)** — Schlick 1994 · Wikipedia. Fresnel R0 ≈ 0.04 for n = 1.5, rising as (1 − cos θ)^5: why the rim is bright and thin.
- **[WCAG 2.2 · 1.4.3 Contrast (Minimum)](https://www.w3.org/WAI/WCAG22/Understanding/contrast-minimum.html)** — W3C WAI. 4.5:1 text, 3:1 large; background images count: the veil's target.
- **[WCAG 2.2 · 1.4.11 Non-text Contrast](https://www.w3.org/WAI/WCAG22/Understanding/non-text-contrast.html)** — W3C WAI. 3:1 for control boundaries and states on glass.
- **[APCA in a nutshell](https://git.apcacontrast.com/documentation/APCA_in_a_Nutshell)** — Myndex. Lc 75 body minimum, 60 content, 45 headlines: a perceptual check for small UI type.
- **[prefers-reduced-transparency](https://developer.mozilla.org/en-US/docs/Web/CSS/@media/prefers-reduced-transparency)** — MDN. Maps to macOS/iOS Reduce Transparency and Windows Transparency effects (web build).
- **[prefers-contrast](https://developer.mozilla.org/en-US/docs/Web/CSS/@media/prefers-contrast)** — MDN. more / less: the Increase Contrast hook for the web build.
- **[accessibilityDisplayShouldReduceTransparency](https://developer.apple.com/documentation/appkit/nsworkspace/accessibilitydisplayshouldreducetransparency)** — Apple Developer. When true, use opaque backgrounds; observe the change notification.
- **[UISettings.AdvancedEffectsEnabled](https://learn.microsoft.com/en-us/uwp/api/windows.ui.viewmanagement.uisettings.advancedeffectsenabled)** — Microsoft Learn. The Windows 'Transparency effects' switch to read.
- **[NSVisualEffectView](https://developer.apple.com/documentation/appkit/nsvisualeffectview)** — Apple Developer. Vibrancy: system label colours work best on blur; behind- vs within-window blending.
- **[HIG: Accessibility](https://developer.apple.com/design/human-interface-guidelines/accessibility)** — Apple. Reduce Motion: avoid z-depth animation and animating in and out of blur.
- **[HIG: Motion](https://developer.apple.com/design/human-interface-guidelines/motion)** — Apple, 2025. Brief, cancellable, none on frequent interactions: agrees with D36.
- **[Animate with springs (WWDC23)](https://developer.apple.com/videos/play/wwdc2023/10158/)** — Apple, 2023. Bounce 0 = no overshoot; our R22 critically damped spring for a pane lift.

## Questions for Jorik

1. Lagoon backdrop: painted *place* (sky → grass bank → water line) or keep it abstract?
2. Greenhouse = Frutiger Eco (white enamel, glass panes, moss, water channels)?
3. Glass only on floating things, tinted (no blur) on docked areas?
4. Gel only on press targets; Play green, Record coral?
5. Glassy UI sounds (orb pop, gel tick): yes or no, and default on or off?
6. Any reference here you want shown inline? (needs your approval and the owner's licence)

### After D187 (glass built, 2026-12-18): still open

7. Floating areas: the editor inside keeps its own opaque wells, so only the frame and header read as glass. Keep that, or let floated editors go see-through?
8. The ⌘⇧R render dialog costs 0.78 ms (budget 0.5): accept it for big dialogs, or give large dialogs a lighter glass (no dispersion bezel)?
9. Dispersion: a hairline rainbow at the rim now. Stronger, or keep it subtle?
10. Motion (D36): may panes lift with a short spring inside Alien Studio only?
11. Greenhouse: its panels live in the Alchemy thread's files; should that thread adopt the Aero sky edge (`float_glass.panelStyled(…, .sky)`) now?
12. Successors: should the Greenhouse follow Frutiger Eco and the Abyss mood Dark Aero/Metalheart, as the board suggests?
