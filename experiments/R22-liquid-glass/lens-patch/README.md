# Lens patch suggestion (R22)

`lens-r22.patch` applies to `~/Desktop/code/lens/Shaders.metal` (not applied: Jorik's repo is left
untouched). `Shaders.metal` here is the patched file; Lens loads shaders at launch, so it can be tried
without a rebuild:

```sh
cd ~/Desktop/code/lens && ./Lens --shaders /path/to/lens-patch/Shaders.metal
./Lens --still bg.png --out out.png --mode glass --shaders /path/to/lens-patch/Shaders.metal \
  --set thickness=51 --set bevel=20 --set magnify=0 --set saturation=1 --set tint=0 --set shadow=0 \
  --set dispersion=0 --set frost=0.6 --set rim=1
```

and, for Lens.mm, the GLASS preset that matches the measurements:
`{51, 20, 1.0, 0, 1, 1.5, 0.0, 0.6, 0.0, 1.0, 0.0, 1.0, 0.0, 36, 40, 0}`
(thickness, bevel, slope, min, max, ior, dispersion, frost, magnify, saturation, tint, rim, shadow,
merge, paintGain, warp). See docs/research/R22-liquid-glass.md §Lens for the before/after numbers.
