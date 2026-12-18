"""Generate R28 moodboard (md + self-contained html) from one card list.
Usage: python3 -I gen_moodboard.py docs/research <dir with 560px JPEG thumbs of docs/alien-studio/shots 01,04,05,06> [docs/showcase/aero-glass]
The optional third argument is the R28b prototype renders (JPEGs, embedded as they are)."""
import base64, html, sys, pathlib

ROOT = pathlib.Path(sys.argv[1])
THUMBS = pathlib.Path(sys.argv[2])
PROTO_DIR = pathlib.Path(sys.argv[3]) if len(sys.argv) > 3 else None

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

# ---------------- R28b: the modern line (added 2026-12-13; every URL opened and checked)
group("successors", "Successor aesthetics", "Where Aero went after 2013. CARI has no pages for most subgenre names; community sources are marked as such.", [
 ("Neo-Y2K", "CARI", "https://cari.institute/aesthetics/neo-y2k", "CARI's closest real successor entry: late-2010s Y2K revival, saturated colour, Metalheart forms converging."),
 ("Metalheart", "CARI", "https://cari.institute/aesthetics/metalheart", "Darker chrome-and-depth sibling (c. 1998–2004): a reference for a Dark Aero / Abyss variant."),
 ("Subgenres: Eco, Dark Aero, Technozen…", "unattributed reference page · community", "https://chrislemke.github.io/website_designs/examples/Frutiger_Aero.html", "Lists Frutiger Eco, Dark Aero (glossy black, neon accents), Technozen, Four Colors. Not CARI: treat names as fan taxonomy."),
 ("Frutiger Aero and its sub-genres", "Nataly Ornelas, G.URL, 2024 · community blog", "https://gurlworld.com/frutiger-aero-the-iconic-2000s-tech-and-corporation-aesthetic-and-its-sub-genres/", "Eco, Helvetica Aqua Aero, Floral Metro; notes Cybercore is the style most confused with Aero."),
 ("Liquid Glass as Aero's return", "Nils Bolder, t3n, 2025", "https://t3n.de/news/apple-frutiger-aero-gen-z-design-2000er-liquid-glass-1601885/", "Press reads Liquid Glass as a Frutiger Aero echo: gloss, blurred depth, round corners."),
 ("From Aqua and Aero to Liquid Glass", "Taras Mishchenko, Mezha, 2025", "https://mezha.ua/en/articles/vid-aqua-ta-aero-do-liquid-glass-chomu-apple-povertayetsya-do-sklyanogo-interfeysu-302604/", "Aqua → Vista → Liquid Glass lineage; warns blur costs legibility and speed."),
 ("Liquid Glass makes me miss Aero Glass", "Windows Central, 2025", "https://www.windowscentral.com/apple/apple-liquid-glass-wwdc-sorry-imitation-of-windows-vista-aero", "The 'Vista returns' framing in the Windows press (headline-level source)."),
])
group("modern", "Modern & liquid glass", "Apple Liquid Glass, Fluent materials, glassmorphism, and the legibility critiques that followed.", [
 ("Liquid Glass announced", "Apple Newsroom, Jun 2025", "https://www.apple.com/newsroom/2025/06/apple-introduces-a-delightful-and-elegant-new-software-design/", "Reflects and refracts its surroundings, takes colour from content, adapts light/dark, specular highlights on motion."),
 ("Meet Liquid Glass (WWDC25 219)", "Apple, 2025", "https://developer.apple.com/videos/play/wwdc2025/219/", "Lensing bends light; Regular adapts, Clear needs a dimming layer; shadows deepen as glass grows."),
 ("Get to know the new design system (WWDC25 356)", "Apple, 2025", "https://developer.apple.com/videos/play/wwdc2025/356/", "Glass is a functional layer floating above content; concentric radii = parent radius − padding."),
 ("Applying Liquid Glass to custom views", "Apple Developer, 2025", "https://developer.apple.com/documentation/SwiftUI/Applying-Liquid-Glass-to-custom-views", "Group glass in one container for speed and morphing; limit glass effects on screen."),
 ("Glass (.regular / .clear / .identity)", "Apple Developer, 2025", "https://developer.apple.com/documentation/swiftui/glass", "Three variants plus tint and interactive modifiers: the shape of our look tokens."),
 ("Adopting Liquid Glass", "Apple Developer, 2025", "https://developer.apple.com/documentation/technologyoverviews/adopting-liquid-glass", "Sparingly, on key functional elements only; never glass on glass; test reduced transparency/motion."),
 ("HIG: Color (Liquid Glass)", "Apple, 2025", "https://developer.apple.com/design/human-interface-guidelines/color", "Glass has no colour of its own; tint only primary actions; small labels go monochrome."),
 ("iOS 26.1 Clear / Tinted toggle", "Juli Clover, MacRumors, Oct 2025", "https://www.macrumors.com/2025/10/20/ios-26-1-liquid-glass-toggle/", "Tinted raises opacity and contrast system-wide: users want a glass-strength choice."),
 ("Mica material", "Microsoft Learn", "https://learn.microsoft.com/en-us/windows/apps/design/style/mica", "Samples the wallpaper once, opaque; solid fallback on battery saver or transparency off. Our docked-area model."),
 ("Fluent 2: Material", "Microsoft", "https://fluent2.microsoft.design/material", "Mica = base, Acrylic = transient menus and popovers, Smoke = dimming under modals."),
 ("System backdrops", "Microsoft Learn", "https://learn.microsoft.com/en-us/windows/apps/develop/ui/system-backdrops", "TintColor, TintOpacity, LuminosityOpacity, FallbackColor: the parameter set for our pane tokens."),
 ("Glassmorphism in user interfaces", "Michał Malewicz, Hype4, c. 2020", "https://hype4.academy/articles/design/glassmorphism-in-user-interfaces", "Where the glassmorphism name comes from."),
 ("backdrop-filter", "MDN", "https://developer.mozilla.org/en-US/docs/Web/CSS/backdrop-filter", "The CSS primitive behind glassmorphism (Baseline 2024); blur only, no lensing."),
 ("Glassmorphism meets accessibility", "Nicko Syropoulos, Axess Lab, 2025", "https://axesslab.com/glassmorphism-meets-accessibility-can-frosted-glass-be-inclusive/", "Blur alone is not enough: a semi-opaque layer behind text, honour reduced transparency."),
 ("Moving beyond flat design", "Soumyo Chaki, Smashing Magazine, Dec 2026", "https://smashingmagazine.com/2026/12/moving-beyond-flat-design-interactive-experiences", "Glass only sparingly; keep controls and text stable whatever the background does."),
 ("Liquid Glass: mixed reviews", "Sarah Perez, TechCrunch, Jun 2025", "https://techcrunch.com/2025/06/10/love-it-or-hate-it-apples-new-liquid-glass-design-is-getting-mixed-reviews", "Beta 1: unreadable notifications on bright wallpapers; too little blur in Control Center."),
 ("iOS 26 beta 2 fixes Control Center", "Juli Clover, MacRumors, Jun 2025", "https://www.macrumors.com/2025/06/23/ios-26-b2-control-center/", "Apple's first fix: more opacity behind controls."),
 ("Clear/Tinted setting is a win", "Ryan Christoffel, 9to5Mac, Oct 2025", "https://9to5mac.com/2025/10/21/ios-26-1s-new-liquid-glass-setting-is-a-win-for-apple-and-users-alike/", "A user-facing glass-opacity preference as precedent."),
 ("Soaping up Liquid Glass", "Glenn Fleishman, Six Colors, Nov 2025", "https://sixcolors.com/post/2025/11/soaping-up-liquid-glass-less-transparency-more-contrast/", "Tinted changes little; Reduce Transparency and Increase Contrast are the real fixes."),
])
group("makers", "Glass makers now", "Designers and developers doing clean modern liquid glass today. Credit and link; nothing copied.", [
 ("Liquid Glass in the browser", "Chris Feijoo (Kube), 2025", "https://kube.io/blog/liquid-glass-css-svg/", "Snell refraction over a convex-squircle bezel baked into a displacement map, plus a rim specular."),
 ("liquid-glass", "Shu Ding · MIT", "https://github.com/shuding/liquid-glass", "Rounded-rect SDF + smoothstep edge into an SVG displacement filter: the minimal recipe."),
 ("liquid-glass-react", "Max Rovensky", "https://github.com/rdev/liquid-glass-react", "Displacement, blur, saturation, chromatic aberration and 'elasticity' as props."),
 ("liquid-glass-react demo", "Max Rovensky", "https://liquid-glass.maxrovensky.com", "Sliders for refraction, blur and aberration: tune strengths by eye."),
 ("liquidGL", "NaughtyDuk (Edgar Pérez, Abhinav Robinson)", "https://github.com/naughtyduk/liquidGL", "WebGL lens over live page content; blue disperses further than red, strongest at the bevel."),
 ("Infinite liquid glass grid (WebGPU/TSL)", "Filip Kantedal / Shader studio, Codrops, 2026", "https://tympanus.net/codrops/2026/09/08/building-an-infinite-liquid-glass-grid-with-three-js-webgpu-and-tsl/", "Single-pass SDF bevel, refraction, per-channel dispersion and Schlick Fresnel rim in WebGPU."),
 ("liquid-glass-studio", "iyinchao", "https://github.com/iyinchao/liquid-glass-studio", "Smooth-min merged SDF shapes, dispersion, Fresnel and glare angle; a parameter playground."),
 ("Codrops demos: glass", "Codrops (Hans Chiu, BL/S, Yong Su, Felix Turner…)", "https://tympanus.net/codrops/demos/?tag=glass", "A curated, credited index of current glass and refraction demos."),
 ("Fluid Glass", "Hans Chiu, 2025", "https://chiuhans111.github.io/fluidglass/", "Fluid glass over a clock: motion inside glass without moving the UI."),
 ("Figma Glass out of beta", "Figma, Jan 2026", "https://forum.figma.com/product-updates-3/glass-is-officially-out-of-beta-50185", "Glass on any shape or text, an edge-light ('splay') control, bound to design variables."),
 ("Liquid Glass music player", "Jurgen Ploeger (Dribbble)", "https://dribbble.com/jurgenploeger", "A music-adjacent liquid glass concept: the closest genre neighbour we found."),
 ("Car Thing with a Liquid Glass UI", "concept by Bukvity Lorisz · Yanko Design, 2025", "https://www.yankodesign.com/?p=568483", "Glass screen as an accent over physical knobs: glass for display, matte for control."),
])
group("techniques", "Techniques", "Real-time blur, lensing, dispersion, rim light and legibility: the sources behind R28b.", [
 ("Bandwidth-efficient rendering (dual filter)", "Marius Bjørge, ARM, SIGGRAPH 2015", "https://community.arm.com/cfs-file/__key/communityserver-blogs-components-weblogfiles/00-00-00-20-66/siggraph2015_2D00_mmg_2D00_marius_2D00_notes.pdf", "Dual-Kawase: 4 down + 4 up passes ≈ 97×97 blur at 7 % of a Gaussian's bandwidth."),
 ("Gaussian blur with linear sampling", "Daniel Rákos, rastergrid, 2010", "https://www.rastergrid.com/blog/2010/09/efficient-gaussian-blur-with-linear-sampling/", "9 taps in 5 bilinear fetches; exactly the weights in our glass.wgsl blur."),
 ("Next-gen post processing (CoD: AW)", "Jorge Jimenez, SIGGRAPH 2014", "https://www.iryoku.com/next-generation-post-processing-in-call-of-duty-advanced-warfare/", "Mip-pyramid blur with tent upsampling; also the noise we use to rotate frost taps."),
 ("KWin dual-Kawase blur", "Alex Nemeth, KDE, 2018", "https://phabricator.kde.org/D9848", "A desktop compositor's strong, cheap blur: proof for wide frost in a UI."),
 ("Schlick's approximation", "Schlick 1994 · Wikipedia", "https://en.wikipedia.org/wiki/Schlick%27s_approximation", "Fresnel R0 ≈ 0.04 for n = 1.5, rising as (1 − cos θ)^5: why the rim is bright and thin."),
 ("WCAG 2.2 · 1.4.3 Contrast (Minimum)", "W3C WAI", "https://www.w3.org/WAI/WCAG22/Understanding/contrast-minimum.html", "4.5:1 text, 3:1 large; background images count: the veil's target."),
 ("WCAG 2.2 · 1.4.11 Non-text Contrast", "W3C WAI", "https://www.w3.org/WAI/WCAG22/Understanding/non-text-contrast.html", "3:1 for control boundaries and states on glass."),
 ("APCA in a nutshell", "Myndex", "https://git.apcacontrast.com/documentation/APCA_in_a_Nutshell", "Lc 75 body minimum, 60 content, 45 headlines: a perceptual check for small UI type."),
 ("prefers-reduced-transparency", "MDN", "https://developer.mozilla.org/en-US/docs/Web/CSS/@media/prefers-reduced-transparency", "Maps to macOS/iOS Reduce Transparency and Windows Transparency effects (web build)."),
 ("prefers-contrast", "MDN", "https://developer.mozilla.org/en-US/docs/Web/CSS/@media/prefers-contrast", "more / less: the Increase Contrast hook for the web build."),
 ("accessibilityDisplayShouldReduceTransparency", "Apple Developer", "https://developer.apple.com/documentation/appkit/nsworkspace/accessibilitydisplayshouldreducetransparency", "When true, use opaque backgrounds; observe the change notification."),
 ("UISettings.AdvancedEffectsEnabled", "Microsoft Learn", "https://learn.microsoft.com/en-us/uwp/api/windows.ui.viewmanagement.uisettings.advancedeffectsenabled", "The Windows 'Transparency effects' switch to read."),
 ("NSVisualEffectView", "Apple Developer", "https://developer.apple.com/documentation/appkit/nsvisualeffectview", "Vibrancy: system label colours work best on blur; behind- vs within-window blending."),
 ("HIG: Accessibility", "Apple", "https://developer.apple.com/design/human-interface-guidelines/accessibility", "Reduce Motion: avoid z-depth animation and animating in and out of blur."),
 ("HIG: Motion", "Apple, 2025", "https://developer.apple.com/design/human-interface-guidelines/motion", "Brief, cancellable, none on frequent interactions: agrees with D36."),
 ("Animate with springs (WWDC23)", "Apple, 2023", "https://developer.apple.com/videos/play/wwdc2023/10158/", "Bounce 0 = no overshoot; our R22 critically damped spring for a pane lift."),
])

def b64(name):
    return base64.b64encode((THUMBS / f"{name}.jpg").read_bytes()).decode()

OURS = [
 ("01-alien-studio-lagoon", "Lagoon (now)", "One blue everywhere; all areas are the same pale glass, so nothing leads."),
 ("06-mood-daylight", "Daylight (now)", "Orbs and growth read well; small, low-contrast text on light glass."),
 ("05-mood-abyss", "Abyss (now)", "Closest to Dark Aero; needs an aurora and one key light."),
 ("04-voice-tune-and-orbs", "Orbs (now)", "The strongest part; take them to D165 3D with a Fresnel rim and refraction."),
]

# R28b prototypes: TDAW_AERO_GLASS panes over the real arrangement (docs/research/R28b-liquid-aero.md)
PROTO = [
 ("all-four", "All four over the arrangement", "Frost, Clear + dispersion, Aero sky, Brutal: same content, same busy clips behind."),
 ("frost", "Frost", "σ 14 pt, adaptive dark veil, strong lit rim, mild lens. The 'regular' glass: safest for text."),
 ("clear", "Clear + dispersion", "Almost no frost, strong edge lens with RGB split. Beautiful as an object; text needs the veil."),
 ("sky", "Aero sky", "Light glass, sky → aqua tint, soft gloss and bottom glow, dark text. Aero made calm."),
 ("brutal", "Brutal glass", "Flat frost, hard 1 pt border, hard offset shadow, grain, square corners. Fits D169."),
 ("opaque", "Reduce Transparency", "The fallback: opaque surface, rim and shadow kept."),
 ("move-strip", "Moving (frame strip)", "Frost pane gliding across clips: the lens and dispersion follow what is underneath."),
]

# D187 as built (2026-12-18): docs/tests/glass (usertest_glass.py), cropped
BUILT = [
 ("d187-default-menu", "Default look: list menu", "Clear body, Brutal edge (1 pt border, hard offset shadow); soft backings keep each label at 4.5:1 over the clips. 0.18 ms."),
 ("d187-aero-menu", "Alien Studio: list menu", "The same Clear body with the Aero sky edge: sky tint, lit rim, gloss, soft shadow. 0.23 ms."),
 ("d187-default-radial", "Default look: radial menu", "Ten Clear pills in one glass run (one backdrop copy): 0.02 ms per pill. The hot item stays solid."),
 ("d187-aero-radial", "Alien Studio: radial menu", "Aero sky capsules over the clips."),
 ("d187-3die-radial", "3die: radial menu", "Other looks use the Brutal edge."),
 ("d187-default-palette", "Default look: ⌘K palette", "0.40 ms at 2× on the M1 (budget 0.5 ms)."),
 ("d187-aero-palette", "Alien Studio: ⌘K palette", "0.46 ms."),
 ("d187-3die-palette", "3die: ⌘K palette", "0.40 ms."),
 ("d187-default-render", "Default look: ⌘⇧R render dialog", "The largest floating surface: 0.78 ms, over the 0.5 ms budget (cost grows with area)."),
 ("d187-default-float", "Floating area", "The float's frame is glass; the editor inside keeps its own opaque wells. 0.49 ms."),
 ("d187-glass-off", "Settings ▸ Glass ▸ Solid panels", "Also what Reduce Transparency gives: the old solid surfaces, no glass instance, 0.000 ms."),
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
if PROTO_DIR and (PROTO_DIR / "d187-default-menu.jpg").exists():
    md += ["", "## Built: D187 glass in 3DAW (2026-12-18)", ""]
    for n, t, note in BUILT:
        md.append(f"- **{t}** — [`{n}.jpg`](../showcase/aero-glass/{n}.jpg) — {note}")
if PROTO_DIR:
    md += ["", "## Now / prototypes (R28b, our renders)", ""]
    for n, t, note in PROTO:
        md.append(f"- **{t}** — [`{n}.jpg`](../showcase/aero-glass/{n}.jpg) — {note}")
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
"",
"### After D187 (glass built, 2026-12-18): still open",
"",
"7. Floating areas: the editor inside keeps its own opaque wells, so only the frame and header read as glass. Keep that, or let floated editors go see-through?",
"8. The ⌘⇧R render dialog costs 0.78 ms (budget 0.5): accept it for big dialogs, or give large dialogs a lighter glass (no dispersion bezel)?",
"9. Dispersion: a hairline rainbow at the rim now. Stronger, or keep it subtle?",
"10. Motion (D36): may panes lift with a short spring inside Alien Studio only?",
"11. Greenhouse: its panels live in the Alchemy thread's files; should that thread adopt the Aero sky edge (`float_glass.panelStyled(…, .sky)`) now?",
"12. Successors: should the Greenhouse follow Frutiger Eco and the Abyss mood Dark Aero/Metalheart, as the board suggests?",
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
if PROTO_DIR:
    pr = "".join(f'<figure class="shot{" wide" if n in ("all-four", "move-strip") else ""}"><img alt="{e(t)}" src="data:image/jpeg;base64,{base64.b64encode((PROTO_DIR / f"{n}.jpg").read_bytes()).decode()}"><figcaption><b>{e(t)}</b> {e(note)}</figcaption></figure>' for n, t, note in PROTO if (PROTO_DIR / f"{n}.jpg").exists())
    sections.append(f'<section id="proto"><h2>Now / prototypes: floating liquid glass (R28b)</h2><p class="intro">Rendered by 3DAW itself (offscreen, <code>TDAW_AERO_GLASS</code>), over the real arrangement with busy clips so legibility shows. Nothing changes in the app unless that variable is set. Engineering: <code>docs/research/R28b-liquid-aero.md</code>.</p><div class="shots">{pr}</div></section>')
if PROTO_DIR and (PROTO_DIR / "d187-default-menu.jpg").exists():
    bt = "".join(f'<figure class="shot{" wide" if n == "d187-default-render" else ""}"><img alt="{e(t)}" src="data:image/jpeg;base64,{base64.b64encode((PROTO_DIR / f"{n}.jpg").read_bytes()).decode()}"><figcaption><b>{e(t)}</b> {e(note)}</figcaption></figure>' for n, t, note in BUILT if (PROTO_DIR / f"{n}.jpg").exists())
    sections.insert(1, f'<section id="built"><h2>Built: D187 glass in 3DAW</h2><p class="intro">Jorik\'s decision (D187): floating panels and objects are Clear + dispersion glass with a soft backing under text; the default look\'s edge is Brutal glass, Alien Studio and Greenhouse get Aero sky; docked areas stay solid; Reduce Transparency and Settings ▸ Glass ▸ Solid panels fall back to solid at zero cost. Real renders from the 3DAW user test (<code>scripts/usertest_glass.py</code>, 25/25 checks), timed per panel at 2× on an M1 MacBook Pro.</p><div class="shots">{bt}</div></section>')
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
nav = "".join(f'<a href="#{i}">{e(t)}</a>' for i, t in [("now","Now"),("built","Built (D187)"),("proto","Prototypes"),("palette","Palette"),("studies","Studies")] + [(g[0], g[1]) for g in G] + [("q","Questions")])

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
.shot img{display:block;width:100%}.shot.wide{grid-column:1/-1}.shot figcaption{padding:10px 12px;color:#dff4ff;font-size:13px}.shot b{color:#c9f75f}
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
qs = "".join(f"<li value=\"{q.split('.')[0]}\">{e(q.split('. ', 1)[1])}</li>" for q in md[md.index("## Questions for Jorik")+2:] if q[:1].isdigit())
page = f'''<!DOCTYPE html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>R28 — Frutiger Aero moodboard for 3DAW</title><meta name="claude:search" content="A moodboard for a music app's interface: glossy, sky-and-water Frutiger Aero references and its modern liquid-glass successors, shown as linked source cards grouped by theme. It includes in-app renders of floating frosted, dispersive and tinted glass panels over a colourful track arrangement, a palette, CSS material studies and discussion questions. Also known as a design reference board or glassmorphism study."><style>{CSS}</style></head>
<body><header><h1><b>Frutiger Aero</b> moodboard</h1>
<p>R28 + R28b for 3DAW: a cleaner, more modern <b>liquid-glass</b> spin on Aero (floating, dispersive, blurry panes over the base UI; see Prototypes, Modern & liquid glass, Successor aesthetics, Glass makers now, Techniques), Alien Studio, the Specimen Greenhouse look (D164), the 3D orbs (D165) and the Aero glass (D109/D123). Every card links to the original work; nothing by other people is copied here. The only images are 3DAW's own renders and swatches and studies drawn for this board. Research: <code>docs/research/R28-frutiger-aero.md</code>.</p></header>
<nav>{nav}</nav>
{"".join(sections)}
<section id="q"><h2>Questions for Jorik</h2><ol>{qs}</ol></section>
<footer>3DAW · R28 · references are credited links; all trademarks belong to their owners.</footer>
</body></html>'''
(ROOT / "R28-moodboard.html").write_text(page)
print(len(page), sum(len(g[3]) for g in G))
