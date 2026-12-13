# R28 — Frutiger Aero: the aesthetic, its UIs, today's artists, and what 3DAW takes

**Question.** What is Frutiger Aero exactly, which real interfaces were (and are) built in it, who
makes it today, and how do 3DAW's Aero surfaces (Alien Studio, the Specimen **Greenhouse** look
of D164, the orbs of D165, the R22 glass of D109/D123) become *really nice* rather than a
blue-tinted pastiche?

**Answer in short.**
- Frutiger Aero is a **retrospective** name (CARI, 2017/18) for the optimistic, glossy,
  nature-meets-technology look of roughly **2004–2013**: Aqua → Vista/7 → early iPhone → Wii,
  ended by flat design (iOS 7, Metro). Its core is *gloss as affordance* plus *nature as the
  promise of technology*.
- The vocabulary is small and specific: **gel** (opaque, lickable, one hot highlight), **glass**
  (blur + tint + specular + rim), **water** (droplets, bubbles, caustics, aquarium), **sky and
  grass** (macro grass, clouds, aurora, lens flare, bokeh), **humanist sans** type, a palette of
  sky blue, grass green, aqua, white and a little sunny yellow, and **soft, glassy sound**.
- There are many real UIs to study (§3) and an active revival with **MIT-licensed kits**
  (7.css, frutiger-js, Make Aero), desktop glass restorers and even a 2026 Aero-themed synth.
- Today's makers are mostly **small community artists** (r/FrutigerAero's Artist of the Month,
  Neocities spotlights, DeviantArt/Blender Artists), a few **pop-video crews**, ambient
  **musicians**, and the **CARI** researchers (§4).
- For 3DAW (§5): our current Alien Studio look is one blue everywhere with flat, low-contrast
  glass. The fix is **less glass, better glass**: real sky→grass→water *depth* in the backdrop,
  opaque legible data wells, one specular highlight per object with a single soft key light,
  white-rim gel for primary controls only, warm yellow/green accents against the blue, Frutiger-
  class type at sane sizes, and motion that is slow, buoyant and switchable.

Clean-room throughout (D2, D6): we learn principles; we copy no images, icons, sounds, logos or
trade dress. The moodboard ([R28-moodboard.md](R28-moodboard.md),
[R28-moodboard.html](R28-moodboard.html)) **links** to every reference instead of reproducing it.
Earlier groundwork: `docs/alien-studio/research.md` §1 (definition, sub-styles, Aqua, Aero DWM
recipe) — this doc extends it and does not repeat it all.

---

## 1. What it is, the name, the years

- **Definition.** A design style of the mid-2000s to early 2010s that began in UI and spread to
  ads, packaging and media: bright, glossy, skeuomorphic, "technology in harmony with nature".
  https://en.wikipedia.org/wiki/Frutiger_Aero
- **Name.** Frutiger (Adrian Frutiger's typeface, which inspired humanist sans faces like Segoe
  UI) + Windows Aero (Vista's design language). Coined by CARI — the description credits Sofi
  Lee, the attribution section Froyo Tam and Sofi Xian; Wikipedia gives 2018, CARI and daisyUI
  2017. https://cari.institute/aesthetics/frutiger-aero · https://www.cari.institute/team
- **Years.** CARI: c. 2005–2013; Wikipedia: c. 2004–2013. It followed Y2K and was replaced by
  flat design (Metro 2012, iOS 7 2013), with "Frutiger Metro" as the transition.
  https://en.wikipedia.org/wiki/Frutiger_Aero
- **The Frutiger face itself** was never the UI font of a major Aero interface; Segoe UI (Vista)
  drew comparisons with Frutiger Next, and Adrian Frutiger reportedly called them "very similar".
  https://en.wikipedia.org/wiki/Frutiger_Aero ·
  https://www.tomshardware.com/news/vista-segoe-font,1932.html ·
  https://www.datamation.com/trends/designer-says-vista-font-is-original/
- **Revival.** Returned in 2023–24 as Gen-Z nostalgia on TikTok/YouTube/Reddit; read as a
  reaction to flat design and the AI boom; Apple's 2025 Liquid Glass is often described as a
  likely successor (Apple cites visionOS, not Aero).
  https://www.dazeddigital.com/life-culture/article/58103/1/what-is-frutiger-aero-aesthetic-tiktok-msn-messenger-windows-vista-noughties ·
  https://www.creativebloq.com/news/frutiger-aero-aesthetic-resurgance ·
  https://www.apple.com/newsroom/2025/06/apple-introduces-a-delightful-and-elegant-new-software-design/
- **Affordance argument.** CARI's Evan Collins argues glossy, touchable surfaces taught people to
  use touchscreens — gloss *meant* "press me".
  https://www.dazeddigital.com/life-culture/article/58103/1/what-is-frutiger-aero-aesthetic-tiktok-msn-messenger-windows-vista-noughties

## 2. Visual vocabulary

| Element | What it looks like | Source |
|---|---|---|
| **Gel** | Opaque saturated pill; hot white highlight on the top half, soft glow pooled at the bottom (light passing *through* the gel), dark rim; the Aqua default button pulsed | https://en.wikipedia.org/wiki/Aqua_(user_interface) · https://www.sitepoint.com/building-buttons-photoshop-2/ · https://www.oreilly.com/library/view/painting-the-web/9780596515096/ch05s02.html |
| **Glass** | Blur what is behind → tint (multiply) → specular gradient → rim + shadow; Fluent's acrylic adds an exclusion layer for legibility and a fine noise | https://en.wikipedia.org/wiki/Windows_Aero · https://learn.microsoft.com/en-us/windows/apps/design/style/acrylic |
| **Water** | Droplets, bubbles, aquarium fish, ripples, caustics, underwater light; the "aquatic" offshoot | https://en.wikipedia.org/wiki/Frutiger_Aero · https://gurlworld.com/frutiger-aero-the-iconic-2000s-tech-and-corporation-aesthetic-and-its-sub-genres/ |
| **Sky & grass** | Blue sky, white cumulus, macro grass with dew, green hills (Bliss lineage) | https://cari.institute/aesthetics/frutiger-aero · https://windowswallpaper.miraheze.org/wiki/Img36_(Windows_Vista) |
| **Light** | Aurora ribbons, lens flare, bokeh, light streaks ("flare" motif from Vista's Aurora wallpaper) | https://cari.institute/aesthetics/frutiger-aero · https://windowswallpaper.miraheze.org/wiki/Img36_(Windows_Vista) |
| **Chrome & objects** | Skeuomorphic, rounded "blobjects": iPod, Pro Mouse, Wii, VAIO; reflective black tables (Cover Flow) | https://uwaterloo.ca/computer-museum/exhibits/frutiger-aero-future-2000s · https://www.apple.com/newsroom/2006/09/12Apple-Announces-iTunes-7-with-Amazing-New-Features/ |
| **Lighting model** | One big soft area light (Aero) vs. key + fill + rim (later "cybermorphism") | https://www.deviantart.com/alaxelc198/art/Frutiger-Aero-and-The-Upcoming-3D-Aesthetic-973399121 |
| **Type** | Humanist sans (Frutiger, Segoe UI, Myriad); daisyUI suggests open alternatives Nunito Sans, Varela Round, Quicksand | https://cari.institute/aesthetics/frutiger-aero · https://trends.daisyui.com/trend/frutiger-aero/ |
| **Palette** | Sky blue, grass green, aqua, white, sunny yellow; tertiary colours; depth 1, radius 1–2 rem | https://trends.daisyui.com/trend/frutiger-aero/ · https://cari.institute/aesthetics/frutiger-aero |
| **People** | Abstract human silhouettes, optimistic stock-photo humans | https://en.wikipedia.org/wiki/Frutiger_Aero |
| **Sound** | Soft, "glassy" ascending startup motifs (Vista, Robert Fripp with Steve Ball), cheerful looping menu music (Wii channels) | https://rcpmag.com/articles/2006/11/10/the-sound-of-vista.aspx · https://cdm.link/2006/11/10/the-hills-are-alive-with-the-sound-of-vista/ · https://www.vice.com/en/article/replaying-the-pretty-synthwave-tunes-of-the-wii-channels |
| **Motion** | Floating bubbles, rippling water, a gloss sweep, Flip 3D, Genie, ambient time-of-day backgrounds (XMB) | https://trends.daisyui.com/trend/frutiger-aero/ · https://en.wikipedia.org/wiki/XrossMediaBar |

**Sub-styles** (community taxonomy, not canon — see `docs/alien-studio/research.md`): **Dark
Aero** (glossy black + neon, our Abyss mood), **Frutiger Eco** (solar, wind, eco-architecture —
the natural home of the *Greenhouse*), **Technozen** (calm white, light wood, Wii/DS),
**Frutiger Metro** (flat transition), **Aquatic**.
https://aesthetics.fandom.com/wiki/Frutiger_Aero · https://skeuoss.net/blogs/aesthetics/technozen

**What it is not.**
- **Not Y2K:** Y2K is earlier (late '90s–early '00s), chrome-and-silver, cruder 3D; Aero is
  higher-definition and more hopeful. https://en.wikipedia.org/wiki/Frutiger_Aero ·
  https://www.dazeddigital.com/life-culture/article/58103/1/what-is-frutiger-aero-aesthetic-tiktok-msn-messenger-windows-vista-noughties
- **Not vaporwave:** vaporwave (2010s) is ironic — consumerism parody, '80s synth, Greek busts,
  '90s Microsoft motifs. Aero is sincere. https://en.wikipedia.org/wiki/Vaporwave
- **Not McBling, not Metro, not "glassmorphism" alone** — glassmorphism is the frosted-panel
  trend of 2020 that took only the glass. https://www.nngroup.com/articles/glassmorphism/
- **Not AI pastiche:** much revival imagery is AI-generated, which Avcı calls a "false
  historical narrative". https://en.wikipedia.org/wiki/Frutiger_Aero

**Critique to keep in mind.** Naïve techno-optimism and greenwashing; the style does not adapt
across devices as well as flat design (Sofi Lee in Dazed); translucency hurts legibility (NN/g).
https://www.dazeddigital.com/life-culture/article/58103/1/what-is-frutiger-aero-aesthetic-tiktok-msn-messenger-windows-vista-noughties ·
https://www.nngroup.com/articles/glassmorphism/

## 3. Real UIs in the style ("is there any Frutiger Aero UI?" — yes, many)

### 3.1 Period (2001–2013)

| UI | Year | What makes it Aero / what to learn | Source |
|---|---|---|---|
| Mac OS X **Aqua** | 2001–2014 | Water-styled gel controls, pulsing default button, translucency, Genie; the ancestor | https://en.wikipedia.org/wiki/Aqua_(user_interface) |
| Windows **Vista** Aero | 2006/07 | GPU-composited blurred, tintable glass frames, Flip 3D, live thumbnails, Segoe UI | https://en.wikipedia.org/wiki/Windows_Aero |
| Windows **7** Aero | 2009 | Same glass made *functional*: Peek, Snap, Shake | https://en.wikipedia.org/wiki/Windows_Aero |
| Vista **Aurora** / Win 7 **Harmony** wallpapers | 2006/09 | Aurora over a green hill → "flare" motif reused in Explorer | https://windowswallpaper.miraheze.org/wiki/Img36_(Windows_Vista) · https://github.com/maxik34/Project_7 |
| Vista **sound scheme** | 2006 | Fripp soundscapes; "two ascending glassy melodies" | https://rcpmag.com/articles/2006/11/10/the-sound-of-vista.aspx · https://cdm.link/2006/11/10/the-hills-are-alive-with-the-sound-of-vista/ |
| **Windows Media Center** | 2007–09 | 10-foot UI, horizontal scrolling, focused item grows, white on blue | https://en.wikipedia.org/wiki/Windows_Media_Center |
| **Windows Media Player 11/12** | 2006/09 | Glossy black frame; floating Now Playing controls | https://en.wikipedia.org/wiki/Windows_Media_Player_11 |
| **Windows Live Messenger** 8.5/2009 | 2007–09 | Vista look, "Scenes" background per user, gem status icons | https://en.wikipedia.org/wiki/Windows_Live_Messenger |
| **iTunes 7** Cover Flow | 2006 | Album "cases" on a highly reflective black table | https://www.apple.com/newsroom/2006/09/12Apple-Announces-iTunes-7-with-Amazing-New-Features/ |
| **iPhone OS 1 – iOS 6** | 2007–12 | Glossy skeuomorphic icons; iOS 7 removed "gloss, shine and skeuomorphism" | https://www.macrumors.com/2013/04/29/details-on-jony-ives-very-very-flat-design-for-ios-7 |
| **Samsung Galaxy S / TouchWiz** | 2010–12 | Named example; Nature UX water-ripple lock screen | https://en.wikipedia.org/wiki/TouchWiz |
| **PSP / PS3 XMB** | 2004–14 | Wave/ribbon background tinted by month and time of day — *ambient, living* | https://en.wikipedia.org/wiki/XrossMediaBar |
| **Xbox 360** Blades / NXE | 2005/08 | Coloured blades, "Neon" visualiser | https://en.wikipedia.org/wiki/Xbox_360_system_software |
| **Wii Menu** + channels | 2006 | Rounded white channel tiles, pointer UI, looping channel music | https://en.wikipedia.org/wiki/Wii_Menu · https://squareenixmusic.com/composers/totaka/projects.shtml |
| **Nintendo DSi Menu / Shop** | 2008 | Wii-channel model on a handheld | https://en.wikipedia.org/wiki/Nintendo_DSi_Menu |
| **KDE 4 Oxygen** | 2008 | Photorealistic icon/theme/sound set; Plasma 4 pictured as example | https://en.wikipedia.org/wiki/Oxygen_Project |
| **Compiz / Beryl** | 2006–07 | GPU desktop effects: cube, wobbly windows | https://en.wikipedia.org/wiki/Compiz |
| **Zune HD** | 2009 | Text-led UI — the *exit* from Aero into Metro | https://en.wikipedia.org/wiki/Zune |
| **Web 2.0 gloss** | 2006–10 | Glossy buttons, reflections, gradient bars | https://24ways.org/2008/shiny-happy-buttons/ · https://hacks.mozilla.org/2009/11/building-beautiful-buttons-with-css-gradients/ |

### 3.2 Revival UIs, themes, kits, libraries (2020s)

| Project | Kind | Licence | Source |
|---|---|---|---|
| **7.css** (khang-nd) | CSS framework recreating Windows 7 | MIT | https://github.com/khang-nd/7.css |
| **frutiger-js** (biagio-scaglia) | CSS core + React; Glass, Gloss, Bevel, Glow, Reflection primitives | MIT | https://github.com/biagio-scaglia/frutiger-js |
| **7-aero-stylesheet** (z2r-yt) | aero.css + demo | MIT | https://github.com/z2r-yt/7-aero-stylesheet |
| **aero-gel.css** (ian-maurmann) | gel stylesheet | MIT | https://github.com/ian-maurmann/aero-gel-css |
| **Make Aero** (Visnalize) | Generators: glossy buttons, orbs, glass windows, sky/underwater/aurora wallpapers | MIT | https://makeaero.com · https://github.com/Visnalize/makeaero |
| **Win7 Simu** (Visnalize) | Windows 7 in the browser/Android, Theme Studio | closed | https://visnalize.com/win7simu |
| **daisyUI trend: Frutiger Aero** | Palette, radius, fonts, motion ideas | — | https://trends.daisyui.com/trend/frutiger-aero/ |
| GitHub topic **frutiger-aero** | ~119 repos (browsers, playgrounds, Hyprland themes) | mixed | https://github.com/topics/frutiger-aero |
| **Aero Dock** | Win 10/11 dock (Tauri, PixiJS); Aero/Ocean/Forest/Aurora/Night themes; honours reduced motion | MIT | https://github.com/TheAgencyMGE/aero-dock |
| **AeroThemePlasma** | Full Win 7 recreation on KDE Plasma 6 (blur, Peek, sounds) | AGPLv3 (AUR) | https://gitdab.com/Cynosphere/aerothemeplasma · https://aur.archlinux.org/packages/aero-theme-plasma |
| **OpenGlass** | Restores Aero Glass on Win 10/11 | GPL-3.0 | https://github.com/ALTaleX531/OpenGlass |
| **DWMBlurGlass** | Blur/Aero/Acrylic/Mica title bars on Win 10/11 | LGPL/GPL-3.0 | https://github.com/Maplespe/DWMBlurGlass |
| **Aero-Glass-XFCE4** | GTK/XFCE theme | CC0 (own material) | https://github.com/xRUS47x/Aero-Glass-XFCE4 |
| **Project_7** | Win 7 wallpapers/icons rebuilt as vector PSDs | CC BY 4.0 (originals © Microsoft) | https://github.com/maxik34/Project_7 |
| **AeroMedia** (On N Off) | Glossy shapes + 50 icons for Unity/Godot | CC BY 4.0 | https://onnoff.itch.io/aero-media |
| **Figma community** | "Frutiger Aero × Solarpunk", skeuomorphic buttons, icon/tab kits | per file | https://www.figma.com/community/file/1191204094834470279/frutiger-aero-x-solarpunk · https://www.designpieces.com/2026/08/frutiger-aero-design-resources/ |
| **Apple Liquid Glass** | Refracting glass control layer, iOS/macOS 26 (successor in spirit) | — | https://developer.apple.com/design/human-interface-guidelines/materials · https://en.wikipedia.org/wiki/Liquid_Glass |
| **Fluent Acrylic / Mica** | Microsoft's descendants of Aero glass; acrylic off in Battery Saver | — | https://learn.microsoft.com/en-us/windows/apps/design/signature-experiences/materials |

### 3.3 Music software

- **Cradle "State Machine: Frutiger Aero"** (Feb 2026) — an instrument openly themed on the
  style: water-drop plucks, bubbling arps, breathy formants, translucent reverbs. Proof that
  "Aero" is now also a *sound* brief. https://rekkerd.org/cradle-releases-state-machine-frutiger-aero/
- **Logic Pro 13 / GarageBand** adopt Liquid Glass translucent menus over dark UIs (2025–26).
  https://synthanatomy.com/2026/11/apple-logic-13-ai-powered-assistant-redesigned-sound-browser-and-more.html ·
  https://www.macrumors.com/2025/11/03/garageband-liquid-glass-update/
- **GarageBand 1.0** (2004) was brushed metal and wood — Aqua-era skeuomorphism, not glass.
  https://actsofvolition.com/2004/01/appleswoodgrain/
- No period DAW with a true glass/gel UI was verified. **3DAW's Aero look has little direct
  competition among DAWs** — an opening, if we do it well.

## 4. Today's artists and communities

The revival is carried mostly by **community artists**, not studios; The Guardian noted much of
it is AI-generated, so primary-source archives and named makers matter.
https://pipedot.org/article/6H4Z8 (Guardian republication)

**Researchers & archives**
- **CARI** — Evan Collins (founder, Y2K archivist since 2014), Sofi Xian, Froyo Tam; named and
  catalogues the style; overhauling the Aero page with Chord Shore. Learn: precise taxonomy by
  period and motif. https://cari.institute/aesthetics/frutiger-aero · https://www.cari.institute/team ·
  feature: https://www.itsnicethat.com/features/the-consumer-aesthetics-research-institute-spotlight-creative-industry-121125
- **Frutiger Aero Archive** (Daniele63) — 2004–2013 design, music and video; primary sources
  instead of pastiche. https://frutigeraeroarchive.org ·
  https://gcdcommunityresourceslist.myblog.arts.ac.uk/?p=2900
- **University of Waterloo Computer Museum** — "Frutiger Aero: The Future of the 2000s" exhibit;
  the hardware "blobjects" belong to the look.
  https://uwaterloo.ca/computer-museum/exhibits/frutiger-aero-future-2000s
- **J.J. McCullough** — video essay "Frutiger Aero: Gen Z's make-believe nostalgia"; sceptical
  counterpoint. https://www.youtube.com/watch?v=9P7H87sdV7k
- **Cosmos "Sequence: Frutiger Aero"** (2026) — curated essay + collection.
  https://www.cosmos.so/sequence/frutiger-aero

**Visual & 3D artists**
- **AlaxELC198** (DeviantArt) — Blender render of an Aero icon vs a "cybermorphism" icon: one soft
  area light vs key/fill/rim. *The* lighting lesson for our orbs.
  https://www.deviantart.com/alaxelc198/art/Frutiger-Aero-and-The-Upcoming-3D-Aesthetic-973399121
- **BespokeCube** (Blender Artists) — "Frutiger rooms", NPR renders of Aero light in liminal
  spaces; featured on BlenderNation. https://blenderartists.org/t/frutiger-rooms/1652418
- **Aurio** — 2D/3D artist and animator, r/FrutigerAero Artist of the Month (Feb 2025); icons
  built as vector outline then airbrush/gradient depth (handles from search text — verify).
  https://www.reddit.com/r/FrutigerAero/comments/1ilvwsc/frutiger_aero_artist_of_the_month_february_2025
- **r/FrutigerAero Artists of the Month** (Liam, Jan 2025; Acaribun, Jun 2025; monthly since).
  https://www.reddit.com/r/FrutigerAero/comments/1hqw4j7/frutiger_aero_artist_of_the_month_january_2025
- **S1m0nc3ll0** (VFX), **Charlotte Rutherford** (director) — Zara Larsson's *Midnight Sun*
  (2025–26), the mainstream pop crossover: water globules, saturated grass, surf-brand gloss.
  **Jason Brooks** — the remix artwork, linked to club-compilation cover gloss.
  https://www.itsnicethat.com/articles/zara-larsson-gary-grimes-culture-column-210926
- **Zac Dov Wiesel** — Audrey Nuna "Mine" video (2024): "shiny, glossy textures and dreamlike
  futurism". https://www.promonews.tv/videos/2024/11/25/audrey-nuna-mine-zac-dov-wiesel/89183
- **Hamad Darwish** — photographer of original Vista wallpapers; the *real photography* under the
  glass. https://istartedsomething.com/20070203/interview-hamad-darwish/

**UI designers & tool makers**
- **Visnalize** — Make Aero, Win7 Simu: parametric gloss/glass recipes. https://makeaero.com
- **khang-nd** — 7.css. https://github.com/khang-nd/7.css
- **LCOOOOD** (Dribbble) — "Frutiger Aero Player" music-player concept: modern layout, Aero chrome.
  https://dribbble.com/shots/21911260--Frutiger-Aero-Player
- **Samuel Bugeľ** (FMK UTB Zlín) — macOS system apps restyled as Aero (activity monitor,
  calculator, dictaphone). https://showcase.fmk.utb.cz/en/digital-design/frutiger-aero/
- **On N Off** — AeroMedia asset pack (CC BY 4.0). https://onnoff.itch.io/aero-media

**Musicians**
- **Vivi Vulture & L a z u l i _ y e l l o w** — *Frutiger Aero* (2024): ambient/plunderphonics;
  a 2004 dentist's-aquarium story; names "Frutiger Eco/Aurora".
  https://vivivulture.bandcamp.com/album/frutiger-aero
- **Mr. Tyler Larson** — *Frutiger Aero* (2025): glossy synths and pads, "eco-futurism, system
  music". https://mrtylerlarson.bandcamp.com/album/frutiger-aero
- **Frutiger PM** — *Aero* (2025), ambient/IDM. https://www.discogs.com/master/4045765-Frutiger-PM-Aero
- **Ghostmemory** — *Frutiger-Mart* (2023), mallsoft.
  https://www.albumoftheyear.org/album/866233-ghostmemory-frutiger-mart.php

**Communities & press**: r/FrutigerAero (https://www.reddit.com/r/FrutigerAero), Dazed (2023),
The Guardian (2023), Creative Bloq (2024), It's Nice That (2026), Windows Central and t3n on Liquid
Glass vs Aero (https://www.windowscentral.com/apple/apple-liquid-glass-wwdc-sorry-imitation-of-windows-vista-aero).

Not found: anyone on Behance/ArtStation branding themselves "Frutiger Aero"; Instagram/TikTok
creators could not be checked without logging in.

## 5. What 3DAW should take

### 5.1 Where we are (honest look at our own renders)

`docs/alien-studio/shots/01-alien-studio-lagoon.png`, `06-mood-daylight.png`: one blue from top
to bottom; every area is the same pale glass, so nothing leads; text is small and low-contrast
on light glass; the backdrop is a gradient with bubbles but no *place* (no sky, horizon, grass or
water surface); gel keys are flat pills; orbs are the best part. The look reads "blue theme",
not Aero.

### 5.2 Principles (each traced to §2–4)

1. **Gloss means "touch me".** Gel only on things you press or drag (transport, primary buttons,
   orbs, the D123 slider bubble). Data surfaces stay matte. (Collins in Dazed; Aqua pulse.)
2. **Glass with a job, and less of it.** Glass only where seeing what's behind matters
   (floating panels, the Specimen orb over the timeline, popovers). Docked areas get *Mica-like*
   tint from the backdrop, not live blur. (Win 7 Peek; Fluent Mica vs Acrylic; NN/g.)
3. **One light.** A single soft area key from top-left for every orb, gel and glass rim, so the
   whole screen agrees. (AlaxELC198's comparison.)
4. **A place, not a gradient.** Backdrop = sky (cumulus, aurora at night) → horizon/hill or
   grass → water surface with caustics below. XMB-style ambient change by time of day or project
   tempo. (Vista Aurora; XMB.)
5. **Opposites in the palette.** Sky blue and aqua carry the base; **grass green** and **sunny
   yellow** are the only accents; white rims everywhere; magenta stays for focus only. (daisyUI,
   CARI tertiary colours.)
6. **Humanist type, readable.** A Frutiger-class open sans at ≥ 11 pt for labels, dark text on
   light glass or white on deep wells — never white on pale glass. (`alien-studio/research.md` §4
   lists shippable fonts.)
7. **Slow, buoyant motion, always switchable.** Bubbles rise, light drifts, gel sweeps once on
   hover; springs underdamped but short; Motion switch + macOS Reduce Motion/Transparency
   respected. (daisyUI motion; Aero Dock; Apple HIG.)
8. **Sound is part of the material.** UI clicks and orb pops as soft, glassy, rising two-note
   motifs, optional and level-safe. (Vista sounds, Wii channels, Cradle's patch names.)

### 5.3 Per surface

| Surface | Materials | Light | Motion | Type & colour | Sound-UI metaphor |
|---|---|---|---|---|---|
| **Alien Studio backdrop** (`Backdrop.lagoon/daylight/abyss`) | Painted sky with clouds → grass bank → water line; under-water caustics; Abyss = Dark Aero (glossy black + aurora) | Sun upper-left; lens flare once, faint | Clouds drift, caustics crawl, bubbles rise; frozen when Motion = Off | Sky `#bfe9ff→#3aa7e6`, water `#0a6fae→#053a63`, grass `#7ccf3a` | Tempo sets drift speed; loudness sets caustic brightness |
| **Glass areas** (`aero.glass`) | Two classes: *docked* = tinted Mica (no blur), *floating* = R22 glass with specular + white 1 px rim | Top specular band 12–18 % white, bottom inner glow | None at rest | Dark text on light glass ≥ 4.5:1; guard in `theme.zig` already measures it | — |
| **Data wells** (arrangement, piano roll, meters) | Opaque deep-water wells, matte | Inset shadow only | — | Phosphor/aqua on `#03161f`; clips in leaf/aqua/sky/amber | — |
| **Gel keys & transport** | Real gel: saturated body, hot top highlight ending at 45 %, glow pooled at the bottom, dark rim | Same key light | Gloss sweep on hover, 1 press squash (D65 springs) | Play = grass green gel, Record = coral gel, others white/aqua | Soft glassy tick on press |
| **Orbs / Specimen (D159, D165)** | Glass sphere with liquid inside, Fresnel rim, refraction of the backdrop, caustic spot on the "table" | One key + environment from the backdrop | Breathes, bubbles inside, wobble on drop onto MIDI/rack | Liquid colour = timbre family | Pop + rising bubble on placement; drip when it lands on a track |
| **Greenhouse look (D164)** | **Frutiger Eco**: white enamel frames, glass panes with condensation, real leaves and moss, water channels, brass only as fittings | Daylight through panes, dappled leaf shadows | Leaves sway with LFOs, condensation trickles with release | White, leaf green, sky; amber for "heat" | Genes as seeds/sprouts; helix as a climbing vine on a glass trellis |
| **Sliders/switches (D109, D123)** | Keep R22 macOS bubble; add Aero rim + tiny specular in Aero only | Same key | Bubble ×1.25 on drag | Track tinted aqua; Specimen gets leaf green | — |

### 5.4 Avoid

- Glass everywhere (nothing leads; legibility drops) — NN/g, our own shots.
- White text on pale glass; tiny text; glow on text.
- More than one light direction; chrome bevels on every edge; heavy lens flares.
- Stock-photo people, fish clip-art, AI-generated pastiche, copied Vista/Wii art or sounds.
- Animated backgrounds that steal CPU/GPU during playback: freeze motion while recording; follow
  Battery Saver like Acrylic does; keep backdrop ≤ the R22 budget (~180 µs).
- Confusing Aero with vaporwave/Y2K chrome.

### 5.5 Proposed next steps (for discussion, not decided)

1. Paint a real backdrop *place* (sky/grass/water) for Lagoon and Daylight; keep it a cheap
   shader + one baked plate.
2. Split glass into docked (tint) vs floating (R22 blur) and re-measure contrast.
3. A gel-key shader pass (highlight/glow/rim) with a single global light vector.
4. Greenhouse = Frutiger Eco; first board after Jorik picks from the moodboard.
5. Optional: two or three tiny UI sounds (orb pop, gel tick) made in 3DAW itself.
