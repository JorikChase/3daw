"""Generate R28 moodboard (md + self-contained html) from one card list.
Usage: python3 -I gen_moodboard.py docs/research <dir with 560px JPEG thumbs of docs/alien-studio/shots 01,04,05,06>"""
import base64, html, sys, pathlib

ROOT = pathlib.Path(sys.argv[1])
THUMBS = pathlib.Path(sys.argv[2])

G = []  # (id, title, intro, cards[(title, by, url, take)])
def group(gid, title, intro, cards): G.append((gid, title, intro, cards))

group("glass", "Glass & gel", "How light sits on and passes through a surface.", [
 ("Aqua (Mac OS X)", "Apple, 2001 · Wikipedia", "https://en.wikipedia.org/wiki/Aqua_(user_interface)", "Gel = opaque body, hot top highlight, glow pooled at the bottom; the default button pulsed."),
 ("Windows Aero glass", "Microsoft, Vista/7 · Wikipedia", "https://en.wikipedia.org/wiki/Windows_Aero", "Blur → tint → specular → rim + shadow. Glass that lets you peek, not decoration."),
 ("Acrylic material recipe", "Microsoft Fluent docs", "https://learn.microsoft.com/en-us/windows/apps/design/style/acrylic", "Adds an exclusion layer for legibility and fine noise; switched off in Battery Saver."),
 ("Liquid Glass / Materials HIG", "Apple, 2025", "https://developer.apple.com/design/human-interface-guidelines/materials", "'Regular' glass adjusts blur and luminosity to protect text: our docked-area model."),
 ("Aero icon vs 3D icon lighting", "AlaxELC198 (DeviantArt)", "https://www.deviantart.com/alaxelc198/art/Frutiger-Aero-and-The-Upcoming-3D-Aesthetic-973399121", "One soft area light = Aero. Use one key light for every orb and gel."),
 ("Make Aero generators", "Visnalize · MIT", "https://makeaero.com", "Parametric glossy buttons, orbs and glass windows to tune values against."),
 ("frutiger-js primitives", "biagio-scaglia · MIT", "https://github.com/biagio-scaglia/frutiger-js", "Glass / Gloss / Bevel / Glow / Reflection as separate layers, the same split as our shader."),
 ("Shiny buttons: gel, wet, glass", "Painting the Web (O'Reilly)", "https://www.oreilly.com/library/view/painting-the-web/9780596515096/ch05s02.html", "The three kinds of gloss, told apart by how hard the reflection edge is."),
])
group("water", "Water & bubbles", "Liquid inside and around the objects.", [
 ("Frutiger Aero, aquatic motifs", "Wikipedia", "https://en.wikipedia.org/wiki/Frutiger_Aero", "Water, droplets, tropical fish: keep the droplets and bubbles, skip the clip-art fish."),
 ("Frutiger Aero (album)", "Vivi Vulture & L a z u l i _ y e l l o w, 2024", "https://vivivulture.bandcamp.com/album/frutiger-aero", "An aquarium in a 2004 waiting room: the mood of the Lagoon backdrop."),
 ("Midnight Sun video", "Zara Larsson · dir. Charlotte Rutherford · VFX S1m0nc3ll0", "https://www.itsnicethat.com/articles/zara-larsson-gary-grimes-culture-column-210926", "Big water globules over saturated grass; how a drop lands (D165 orb landing)."),
 ("TouchWiz Nature UX", "Samsung, 2012 · Wikipedia", "https://en.wikipedia.org/wiki/TouchWiz", "Water ripple on touch, a cheap and lovely feedback for drops."),
 ("Underwater & bubble wallpapers", "Make Aero (Visnalize)", "https://makeaero.com", "Bubble rim and caustic light as tunable parameters."),
])
group("nature", "Nature, sky & light", "The backdrop should be a place, not a gradient.", [
 ("Vista 'Aurora' wallpaper", "Microsoft, 2006 · wallpaper wiki", "https://windowswallpaper.miraheze.org/wiki/Img36_(Windows_Vista)", "Aurora over a green hill → the flare motif. Abyss mood = night aurora."),
 ("Vista wallpaper photography", "Hamad Darwish (interview)", "https://istartedsomething.com/20070203/interview-hamad-darwish/", "Real photographed sky and coast under the glass: paint a real place."),
 ("CARI: Frutiger Aero", "Consumer Aesthetics Research Institute", "https://cari.institute/aesthetics/frutiger-aero", "Aurora, bokeh, macro grass, tertiary palette: the canonical motif list."),
 ("XrossMediaBar", "Sony PSP/PS3 · Wikipedia", "https://en.wikipedia.org/wiki/XrossMediaBar", "Background tint follows month and time of day: an ambient, living backdrop."),
 ("Frutiger Aero × Solarpunk", "Figma Community file", "https://www.figma.com/community/file/1191204094834470279/frutiger-aero-x-solarpunk", "Frutiger Eco direction: the closest match for the Greenhouse look."),
 ("Frutiger rooms", "BespokeCube (Blender Artists)", "https://blenderartists.org/t/frutiger-rooms/1652418", "Aero light carried into stylised interiors; a guide for the Greenhouse."),
 ("Waterloo exhibit", "University of Waterloo Computer Museum", "https://uwaterloo.ca/computer-museum/exhibits/frutiger-aero-future-2000s", "Optimistic green future and rounded 'blobject' hardware."),
])
group("chrome", "UI chrome", "Real interfaces: what each one does well.", [
 ("Windows 7 Peek / Snap", "Microsoft, 2009", "https://en.wikipedia.org/wiki/Windows_Aero", "Glass earns its place when it shows you what is behind."),
 ("Windows Media Center", "Microsoft, 2007", "https://en.wikipedia.org/wiki/Windows_Media_Center", "Focused item grows; white on deep blue; horizontal flow. Browser idea."),
 ("iTunes 7 Cover Flow", "Apple, 2006", "https://www.apple.com/newsroom/2006/09/12Apple-Announces-iTunes-7-with-Amazing-New-Features/", "Objects on a reflective black table; orbs on the synth rack (D165)."),
 ("Wii Menu", "Nintendo, 2006 · Wikipedia", "https://en.wikipedia.org/wiki/Wii_Menu", "Rounded white tiles, calm grid: Technozen for the preset browser."),
 ("Windows Live Messenger 'Scenes'", "Microsoft, 2009", "https://en.wikipedia.org/wiki/Windows_Live_Messenger", "Per-user backdrop: per-project or per-collaborator scene."),
 ("Frutiger Aero Player", "LCOOOOD (Dribbble)", "https://dribbble.com/shots/21911260--Frutiger-Aero-Player", "Modern layout with Aero chrome on top: the balance we want."),
 ("macOS apps restyled as Aero", "Samuel Bugeľ, FMK UTB", "https://showcase.fmk.utb.cz/en/digital-design/frutiger-aero/", "Dense utility UIs (activity monitor, dictaphone) made Aero and still usable."),
 ("7.css", "khang-nd · MIT", "https://github.com/khang-nd/7.css", "Faithful Win7 control metrics for reference."),
 ("Aero Dock", "TheAgencyMGE · MIT", "https://github.com/TheAgencyMGE/aero-dock", "Ocean/Forest/Aurora/Night themes plus reduced-motion support: the theme-family model."),
 ("AeroThemePlasma", "KDE Plasma 6 · AGPLv3", "https://gitdab.com/Cynosphere/aerothemeplasma", "Full desktop: blur, colourisation, Peek, sounds, all in one system."),
 ("State Machine: Frutiger Aero", "Cradle, 2026", "https://rekkerd.org/cradle-releases-state-machine-frutiger-aero/", "A synth themed on Aero: proof the brief also works as sound."),
])
group("type", "Type & colour", "Humanist, open, readable.", [
 ("Segoe UI vs Frutiger Next", "Tom's Hardware, 2006", "https://www.tomshardware.com/news/vista-segoe-font,1932.html", "The house face was a Frutiger-like humanist sans; pick an open-licence equivalent."),
 ("daisyUI trend: Frutiger Aero", "daisyUI", "https://trends.daisyui.com/trend/frutiger-aero/", "Sky, grass, aqua, white, sun; radius 1–2 rem; Nunito Sans / Varela Round / Quicksand."),
 ("Glassmorphism usability", "Nielsen Norman Group", "https://www.nngroup.com/articles/glassmorphism/", "Low translucency kills contrast: control what is behind text, offer reduce-transparency."),
 ("Fonts we can ship", "3DAW alien-studio research §4", "../alien-studio/research.md", "Our already-vetted open fonts list."),
])
group("motion", "Motion & sound", "Buoyant, slow, switchable; glassy sound.", [
 ("The sound of Vista", "Redmond Mag, 2006", "https://rcpmag.com/articles/2006/11/10/the-sound-of-vista.aspx", "Softer, cleaner sounds to match the theme: UI sound as material."),
 ("'Two ascending glassy melodies'", "CDM, 2006", "https://cdm.link/2006/11/10/the-hills-are-alive-with-the-sound-of-vista/", "A rising two-note glassy motif for orb pop and confirm."),
 ("Wii channel music", "Vice", "https://www.vice.com/en/article/replaying-the-pretty-synthwave-tunes-of-the-wii-channels", "Gentle looping menu music; optional ambience in Alien Studio."),
 ("Frutiger Aero (album)", "Mr. Tyler Larson, 2025", "https://mrtylerlarson.bandcamp.com/album/frutiger-aero", "'System music': glossy pads. A preset-pack brief for Specimen."),
 ("Aqua Genie & pulse", "Wikipedia", "https://en.wikipedia.org/wiki/Aqua_(user_interface)", "Motion that carries meaning (the default pulses), not idle wiggle."),
 ("Mine (music video)", "Audrey Nuna · dir. Zac Dov Wiesel", "https://www.promonews.tv/videos/2024/11/25/audrey-nuna-mine-zac-dov-wiesel/89183", "Glossy dreamlike motion: reference for an orb's 'breathing'."),
])
group("artists", "Today's artists & communities", "Who is making it now: credit them, link to them, don't copy them.", [
 ("CARI team", "Evan Collins, Sofi Xian, Froyo Tam", "https://www.cari.institute/team", "Named the style; precise taxonomy keeps our brief honest."),
 ("Frutiger Aero Archive", "Daniele63", "https://frutigeraeroarchive.org", "Primary 2004–13 sources instead of AI pastiche."),
 ("r/FrutigerAero", "community · Artist of the Month", "https://www.reddit.com/r/FrutigerAero", "Where current Aero artists show work (e.g. Aurio, Liam, Acaribun)."),
 ("Aurio, Artist of the Month Feb 2025", "r/FrutigerAero", "https://www.reddit.com/r/FrutigerAero/comments/1ilvwsc/frutiger_aero_artist_of_the_month_february_2025", "Vector outline + airbrush depth: a cheap icon method."),
 ("Cosmos: Sequence Frutiger Aero", "Cosmos, 2026", "https://www.cosmos.so/sequence/frutiger-aero", "A curated contemporary collection to browse together."),
 ("Gen Z's make-believe nostalgia", "J.J. McCullough (YouTube)", "https://www.youtube.com/watch?v=9P7H87sdV7k", "Sceptical counterpoint: keep it useful, not nostalgic."),
 ("AeroMedia pack", "On N Off (itch.io) · CC BY 4.0", "https://onnoff.itch.io/aero-media", "Shapes and icons under an open licence; the one set we could legally use (with credit)."),
 ("Creative Bloq on the resurgence", "Natalie Fear, 2024", "https://www.creativebloq.com/news/frutiger-aero-aesthetic-resurgance", "Press overview of revival creators."),
])

def b64(name):
    return base64.b64encode((THUMBS / f"{name}.jpg").read_bytes()).decode()

OURS = [
 ("01-alien-studio-lagoon", "Lagoon (now)", "One blue everywhere; all areas are the same pale glass, so nothing leads."),
 ("06-mood-daylight", "Daylight (now)", "Orbs and growth read well; small, low-contrast text on light glass."),
 ("05-mood-abyss", "Abyss (now)", "Closest to Dark Aero; needs an aurora and one key light."),
 ("04-voice-tune-and-orbs", "Orbs (now)", "The strongest part; take them to D165 3D with a Fresnel rim and refraction."),
]

PALETTE = [
 ("Sky high", "#bfe9ff"), ("Sky", "#3aa7e6"), ("Aqua", "#2fe6d6"), ("Deep water", "#0a6fae"),
 ("Abyss", "#053a63"), ("Well", "#03161f"), ("Grass", "#7ccf3a"), ("Leaf", "#86e05a"),
 ("Sun", "#ffd84a"), ("Coral (rec)", "#ff6b7a"), ("Rim white", "#ffffff"), ("Enamel (Greenhouse)", "#f3f7f2"),
]

# ---------------- markdown
md = ["# R28 moodboard — Frutiger Aero for 3DAW",
"",
"For discussion with Jorik. Companion to [R28-frutiger-aero.md](R28-frutiger-aero.md); the same cards as",
"[R28-moodboard.html](R28-moodboard.html), which also shows our own renders, palette and CSS material studies.",
"",
"**No copied images.** Every reference is a link to the original; nothing by other people is",
"downloaded or reproduced. The only pictures in the HTML are 3DAW's own renders",
"(`docs/alien-studio/shots/`) and swatches derived for this board.",
""]
md += ["## Where 3DAW is now (our renders)", ""]
for n, t, note in OURS:
    md.append(f"- **{t}** — [`{n}.png`](../alien-studio/shots/{n}.png) — {note}")
md += ["", "## Palette (derived)", "", "| Name | Hex |", "|---|---|"]
md += [f"| {n} | `{h}` |" for n, h in PALETTE]
md.append("")
for gid, title, intro, cards in G:
    md += [f"## {title}", "", f"_{intro}_", ""]
    for t, by, url, take in cards:
        md.append(f"- **[{t}]({url})** — {by}. {take}")
    md.append("")
md += ["## Questions for Jorik", "",
"1. Lagoon backdrop: painted *place* (sky → grass bank → water line) or keep it abstract?",
"2. Greenhouse = Frutiger Eco (white enamel, glass panes, moss, water channels)?",
"3. Glass only on floating things, tinted (no blur) on docked areas?",
"4. Gel only on press targets; Play green, Record coral?",
"5. Glassy UI sounds (orb pop, gel tick): yes or no, and default on or off?",
"6. Any reference here you want shown inline? (needs your approval and the owner's licence)",
""]
(ROOT / "R28-moodboard.md").write_text("\n".join(md))

# ---------------- html
e = html.escape
def card(t, by, url, take):
    return (f'<a class="card" href="{e(url)}" target="_blank" rel="noopener">'
            f'<span class="ct">{e(t)}</span><span class="by">{e(by)}</span>'
            f'<span class="take">{e(take)}</span><span class="url">{e(url.replace("https://",""))[:60]}</span></a>')

sections = []
ours = "".join(f'<figure class="shot"><img alt="{e(t)}" src="data:image/jpeg;base64,{b64(n)}"><figcaption><b>{e(t)}</b> {e(note)}</figcaption></figure>' for n, t, note in OURS)
sections.append(f'<section id="now"><h2>Where 3DAW is now</h2><p class="intro">Our own offscreen renders (Alien Studio, D78). The critique drives the proposals below.</p><div class="shots">{ours}</div></section>')
sw = "".join(f'<div class="sw"><i style="background:{h}"></i><b>{e(n)}</b><code>{h}</code></div>' for n, h in PALETTE)
sections.append(f'<section id="palette"><h2>Palette (derived)</h2><p class="intro">Sky and water carry the base; grass and sun are the only accents; white rims.</p><div class="sws">{sw}</div></section>')
sections.append('''<section id="studies"><h2>Material studies (CSS, ours)</h2><p class="intro">Takeaways drawn live: one key light from the top left, a specular band, a pooled glow, a white rim. Hover the gel.</p>
<div class="studies">
 <div class="stage sky"><div class="orb"><span class="liq"></span><span class="spec"></span></div><p>Glass orb: Fresnel rim, liquid inside, one highlight, shadow on the table</p></div>
 <div class="stage grass"><button class="gel play">Play</button><button class="gel rec">Rec</button><button class="gel neutral">Grow</button><p>Gel keys: hot top highlight to 45%, glow pooled at the bottom, dark rim</p></div>
 <div class="stage sea"><div class="panel"><b>Docked glass (tint, no blur)</b><span>Dark text on light glass, ≥ 4.5:1</span></div><div class="panel float"><b>Floating glass</b><span>Blur + specular + white rim</span></div><p>Water panel: caustics behind, legible text in front</p></div>
</div></section>''')
for gid, title, intro, cards in G:
    sections.append(f'<section id="{gid}"><h2>{e(title)}</h2><p class="intro">{e(intro)}</p><div class="grid">{"".join(card(*c) for c in cards)}</div></section>')
nav = "".join(f'<a href="#{i}">{e(t)}</a>' for i, t in [("now","Now"),("palette","Palette"),("studies","Studies")] + [(g[0], g[1]) for g in G] + [("q","Questions")])

CSS = r'''
*{box-sizing:border-box}html{scroll-behavior:smooth}
body{margin:0;font:15px/1.45 "Segoe UI","Frutiger","Myriad Pro","Nunito Sans","Helvetica Neue",system-ui,sans-serif;color:#06283f;
 background:linear-gradient(180deg,#bfe9ff 0,#8fd3f7 22%,#e9fbff 38%,#bfeaa0 39%,#7ccf3a 44%,#2f8fd0 46%,#0a6fae 70%,#053a63 100%) fixed}
header{padding:48px 6vw 24px;color:#063a5c}
h1{font-weight:300;font-size:44px;margin:0;letter-spacing:-.5px}h1 b{font-weight:600}
header p{max-width:760px;margin:10px 0 0}
nav{position:sticky;top:0;z-index:5;display:flex;flex-wrap:wrap;gap:6px;padding:10px 6vw;background:rgba(255,255,255,.55);backdrop-filter:blur(14px) saturate(1.4);-webkit-backdrop-filter:blur(14px) saturate(1.4);border-bottom:1px solid rgba(255,255,255,.9);box-shadow:0 4px 16px rgba(6,50,90,.15)}
nav a{font-size:13px;text-decoration:none;color:#063a5c;padding:4px 12px;border-radius:999px;background:linear-gradient(#fff,#d9f2ff);border:1px solid #9fd3ef;box-shadow:inset 0 1px #fff}
nav a:hover{background:linear-gradient(#fff,#bfe9ff)}
section{margin:22px 6vw;padding:22px 24px 26px;border-radius:20px;background:rgba(255,255,255,.62);backdrop-filter:blur(18px) saturate(1.3);-webkit-backdrop-filter:blur(18px) saturate(1.3);border:1px solid rgba(255,255,255,.95);box-shadow:0 10px 30px rgba(6,50,90,.18),inset 0 1px #fff;position:relative;overflow:hidden}
section::before{content:"";position:absolute;inset:0 0 auto 0;height:46px;background:linear-gradient(rgba(255,255,255,.7),rgba(255,255,255,0));pointer-events:none}
h2{margin:0 0 4px;font-weight:600;font-size:22px;color:#053a63}
.intro{margin:0 0 16px;color:#22506f}
.grid{display:grid;grid-template-columns:repeat(auto-fill,minmax(250px,1fr));gap:14px}
.card{display:flex;flex-direction:column;gap:4px;padding:14px 16px;border-radius:14px;text-decoration:none;color:#06283f;background:linear-gradient(180deg,#ffffff 0,#f2fbff 48%,#e2f5ff 52%,#f4fcff 100%);border:1px solid #b9e2f6;box-shadow:0 2px 6px rgba(6,50,90,.12),inset 0 1px #fff;transition:transform .18s cubic-bezier(.3,1.6,.5,1),box-shadow .18s}
.card:hover{transform:translateY(-3px);box-shadow:0 10px 20px rgba(6,50,90,.2),inset 0 1px #fff}
.ct{font-weight:600;font-size:15px;color:#053a63}.by{font-size:12px;color:#2b6a8f}.take{font-size:14px}.url{font-size:11px;color:#4f8db0;margin-top:auto;word-break:break-all}
.shots{display:grid;grid-template-columns:repeat(auto-fill,minmax(280px,1fr));gap:14px}
.shot{margin:0;border-radius:14px;overflow:hidden;background:#03161f;box-shadow:0 4px 14px rgba(6,50,90,.25)}
.shot img{display:block;width:100%}.shot figcaption{padding:10px 12px;color:#dff4ff;font-size:13px}.shot b{color:#c9f75f}
.sws{display:grid;grid-template-columns:repeat(auto-fill,minmax(130px,1fr));gap:12px}
.sw{display:flex;flex-direction:column;gap:2px;font-size:12px}.sw i{height:64px;border-radius:12px;border:1px solid rgba(255,255,255,.9);box-shadow:0 2px 6px rgba(6,50,90,.2),inset 0 18px 18px -12px rgba(255,255,255,.7)}.sw code{color:#2b6a8f}
.studies{display:grid;grid-template-columns:repeat(auto-fit,minmax(260px,1fr));gap:14px}
.stage{height:260px;border-radius:16px;position:relative;display:flex;align-items:center;justify-content:center;gap:12px;overflow:hidden;box-shadow:inset 0 0 0 1px rgba(255,255,255,.7)}
.stage p{z-index:3;position:absolute;bottom:8px;left:12px;right:12px;margin:0;font-size:12px;color:#fff;text-shadow:0 1px 2px rgba(0,0,0,.5)}
.sky{background:radial-gradient(120% 70% at 25% 0,#ffffff 0,#bfe9ff 30%,#3aa7e6 75%),#3aa7e6}
.sky::after{content:"";position:absolute;left:0;right:0;bottom:0;height:70px;background:linear-gradient(#9fdc5a,#4f9e22)}
.orb{width:130px;height:130px;border-radius:50%;position:relative;z-index:1;overflow:hidden;transform:translateY(-14px);
 background:radial-gradient(circle at 50% 50%,rgba(255,255,255,0) 58%,rgba(255,255,255,.55) 70%,rgba(255,255,255,.95) 72%,rgba(140,210,255,.6) 74%,rgba(255,255,255,0) 76%),radial-gradient(circle at 35% 30%,rgba(255,255,255,.35),rgba(120,200,255,.15) 60%);
 box-shadow:inset 0 -18px 30px rgba(0,60,120,.35),inset 0 6px 14px rgba(255,255,255,.6),0 30px 18px -18px rgba(0,40,20,.55);animation:breathe 5s ease-in-out infinite}
.liq{position:absolute;left:-10%;right:-10%;bottom:-4%;height:50%;border-radius:45% 55% 0 0/14px 14px 0 0;background:linear-gradient(#5ff0e2,#0a8fd0 60%,#06609e);box-shadow:inset 0 3px 4px -1px rgba(255,255,255,.95);opacity:.85;animation:slosh 5s ease-in-out infinite}
@keyframes slosh{50%{transform:rotate(3deg) translateY(2px)}}
.spec{position:absolute;left:18%;top:9%;width:46%;height:28%;border-radius:50%;background:linear-gradient(rgba(255,255,255,.95),rgba(255,255,255,0));transform:rotate(-18deg)}
@keyframes breathe{50%{transform:translateY(-20px) scale(1.02)}}
.grass{background:linear-gradient(#bfe9ff 0,#e9fbff 45%,#9fdc5a 46%,#4f9e22 100%)}
.gel{font:600 15px/1 inherit;font-family:inherit;color:#fff;padding:14px 22px;border-radius:999px;border:1px solid rgba(0,40,60,.45);cursor:pointer;position:relative;overflow:hidden;text-shadow:0 1px 2px rgba(0,0,0,.65);
 box-shadow:inset 0 -10px 14px -4px rgba(255,255,255,.55),inset 0 1px 0 rgba(255,255,255,.9),0 4px 10px rgba(0,40,60,.35);transition:transform .15s cubic-bezier(.3,1.8,.5,1)}
.gel::before{content:"";position:absolute;left:8%;right:8%;top:2px;height:45%;border-radius:999px;background:linear-gradient(rgba(255,255,255,.8),rgba(255,255,255,.05))}
.gel::after{content:"";position:absolute;top:0;bottom:0;width:40%;left:-60%;background:linear-gradient(100deg,transparent,rgba(255,255,255,.55),transparent);transition:left .5s}
.gel:hover::after{left:120%}.gel:active{transform:scale(.95,.92)}
.play{background:linear-gradient(#a6ee5a,#3f9e18)}.rec{background:linear-gradient(#ff9aa4,#d8203c)}.neutral{background:linear-gradient(#8fe3ff,#1f93e6)}
.sea{flex-direction:column;background:linear-gradient(#0a6fae,#053a63)}
.sea::before{content:"";position:absolute;inset:-40%;background:repeating-radial-gradient(circle at 30% 40%,rgba(160,240,255,.0) 0 18px,rgba(160,240,255,.18) 20px,rgba(160,240,255,0) 24px),repeating-radial-gradient(circle at 70% 60%,rgba(160,240,255,0) 0 26px,rgba(160,240,255,.14) 28px,rgba(160,240,255,0) 33px);animation:caust 14s linear infinite}
@keyframes caust{to{transform:translate(40px,30px) rotate(8deg)}}
.panel{position:relative;z-index:1;width:78%;padding:10px 14px;border-radius:12px;background:rgba(230,248,255,.88);color:#053a63;display:flex;flex-direction:column;font-size:13px;box-shadow:0 4px 12px rgba(0,20,40,.35)}
.panel.float{background:rgba(255,255,255,.28);color:#fff;backdrop-filter:blur(10px);-webkit-backdrop-filter:blur(10px);border:1px solid rgba(255,255,255,.85);box-shadow:inset 0 14px 14px -10px rgba(255,255,255,.7),0 8px 18px rgba(0,20,40,.4)}
ol{margin:0;padding-left:22px}li{margin:4px 0}
footer{margin:10px 6vw 40px;color:#cfeaff;font-size:12px}
@media (prefers-reduced-motion:reduce){*{animation:none!important;transition:none!important}}
@media (prefers-reduced-transparency:reduce){section,nav{background:#f4fbff;backdrop-filter:none}}
'''
qs = "".join(f"<li>{e(q[3:])}</li>" for q in md[md.index("## Questions for Jorik")+2:] if q[:1].isdigit())
page = f'''<!DOCTYPE html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>R28 — Frutiger Aero moodboard for 3DAW</title><style>{CSS}</style></head>
<body><header><h1><b>Frutiger Aero</b> moodboard</h1>
<p>R28 for 3DAW: Alien Studio, the Specimen Greenhouse look (D164), the 3D orbs (D165) and the Aero glass (D109/D123). Every card links to the original work; nothing by other people is copied here. The only images are 3DAW's own renders and swatches and studies drawn for this board. Research: <code>docs/research/R28-frutiger-aero.md</code>.</p></header>
<nav>{nav}</nav>
{"".join(sections)}
<section id="q"><h2>Questions for Jorik</h2><ol>{qs}</ol></section>
<footer>3DAW · R28 · references are credited links; all trademarks belong to their owners.</footer>
</body></html>'''
(ROOT / "R28-moodboard.html").write_text(page)
print(len(page), sum(len(g[3]) for g in G))
