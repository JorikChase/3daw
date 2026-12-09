// Lens — glass v2, with the R22 measurements of macOS 26 Liquid Glass (3DAW
// docs/research/R22-liquid-glass.md): the clear glass samples the backdrop from further INSIDE along
// the normal, d(s) = THICK·exp(−s / (0.4·BEVEL))·(1 − s/BEVEL) points at depth s (fit: THICK 51,
// BEVEL 20, rms 0.65 pt), no plateau magnification, a linear tone (0.0745 + 1.043·c), a thin white
// double rim line in the outer 1 pt (mix ≈ 0.35), no shadow. Settings that used to tune the
// physical slab (IOR, SLOPE, MIN/MAX) are unused by GLASS here; LIQUID keeps the old path.
//
// Geometry is in points, y down, origin top-left: the same space as the view and the lenses.
// The glass is a slab whose height comes from a signed distance field (the smooth union of rounded
// boxes) plus a painted height map. A ray straight down through the slab is bent by Snell's law at
// the curved top surface and travels to the base plane: the horizontal distance it covers is the
// offset into the captured screen. Each colour channel gets its own index of refraction (dispersion).
// On top: frost (a blurred, mip-mapped backdrop), a pull toward the lens centre (magnification),
// saturation, a tint that adapts to the backdrop's brightness, a Fresnel rim with two specular
// lights, and a soft drop shadow outside the shape.

#include <metal_stdlib>
using namespace metal;

struct Lens {
    float2 center;   // points
    float2 half_;    // half size, points
    float radius;    // corner radius, points
    float _pad;
};

// Keep in the same order as `Uniforms` in Lens.mm.
struct Uniforms {
    float2 viewSize;     // points
    float  scale;        // drawable pixels per point
    int    lensCount;
    float  time;
    float  bevel;        // width of the curved edge, points
    float  slope;        // profile exponent (1 = circular arc)
    float  minLevel;     // height levels
    float  maxLevel;
    float  thickness;    // slab height at the plateau, points
    float  ior;
    float  dispersion;   // IOR spread between red and blue
    float  frost;        // backdrop blur, mip level
    float  magnify;      // pull toward the lens centre on the plateau
    float  saturation;
    float  tint;         // adaptive lighten / darken
    float  rim;          // Fresnel rim + specular
    float  shadow;       // drop shadow strength
    float  merge;        // smooth-union radius between lenses, points
    float  paintGain;    // painted height, points per unit of paint
    float  backdropLevels; // mip count of the backdrop texture
    float  warp;         // the February look: displacement along the slope, points per unit slope
};

// ---------------------------------------------------------------- shape

float sdRoundBox(float2 p, float2 b, float r) {
    r = min(r, min(b.x, b.y));
    float2 q = abs(p) - b + r;
    return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r;
}

float smin(float a, float b, float k) {
    if (k <= 0.0) return min(a, b);
    float h = clamp(0.5 + 0.5 * (b - a) / k, 0.0, 1.0);
    return mix(b, a, h) - k * h * (1.0 - h);
}

// Signed distance to the union, plus the index of the nearest lens (for magnification).
float sceneSDF(float2 p, constant Lens *L, int n, float k, thread int &nearest) {
    float d = 1e6;
    float best = 1e6;
    nearest = -1;
    for (int i = 0; i < n; i++) {
        float di = sdRoundBox(p - L[i].center, L[i].half_, L[i].radius);
        if (di < best) { best = di; nearest = i; }
        d = (i == 0) ? di : smin(d, di, k);
    }
    return d;
}

// Height profile from the distance: 0 outside, rising over `bevel` to a plateau.
float profile(float d, constant Uniforms &u) {
    float t = clamp(-d / max(u.bevel, 0.5), 0.0, 1.0);
    float arc = sqrt(max(0.0, 1.0 - (1.0 - t) * (1.0 - t)));  // quarter circle: steep at the rim
    float h = pow(arc, max(u.slope, 0.05));
    return (d < 0.0) ? mix(u.minLevel, u.maxLevel, h) : 0.0;
}

// ---------------------------------------------------------------- full-screen triangle

struct VOut { float4 position [[position]]; };

vertex VOut vertex_main(uint vid [[vertex_id]]) {
    float2 p = float2((vid << 1) & 2, vid & 2);
    VOut o;
    o.position = float4(p * 2.0 - 1.0, 0.0, 1.0);
    return o;
}

// ---------------------------------------------------------------- backdrop

constexpr sampler sLin(filter::linear, mip_filter::linear, address::clamp_to_edge);

float3 backdrop(texture2d<float> tex, float2 uv, float lod) {
    if (lod < 0.25) return tex.sample(sLin, uv).rgb;
    // A small rotated tap pattern at the chosen mip hides the mip's blockiness.
    float2 texel = exp2(lod) / float2(tex.get_width(), tex.get_height());
    float3 c = tex.sample(sLin, uv, level(lod)).rgb * 0.36;
    c += tex.sample(sLin, uv + texel * float2( 0.9,  0.4), level(lod)).rgb * 0.16;
    c += tex.sample(sLin, uv + texel * float2(-0.4,  0.9), level(lod)).rgb * 0.16;
    c += tex.sample(sLin, uv + texel * float2(-0.9, -0.4), level(lod)).rgb * 0.16;
    c += tex.sample(sLin, uv + texel * float2( 0.4, -0.9), level(lod)).rgb * 0.16;
    return c;
}

// Horizontal distance (points) a vertical ray covers inside a slab of height z under normal n.
float2 refractOffset(float3 n, float z, float ior) {
    float3 r = refract(float3(0, 0, -1), n, 1.0 / ior);
    return r.xy / max(-r.z, 0.05) * z;
}

// ---------------------------------------------------------------- glass

fragment float4 fragment_main(VOut in [[stage_in]],
                              texture2d<float> screen [[texture(0)]],
                              texture2d<float> paint  [[texture(1)]],
                              constant Uniforms &u    [[buffer(0)]],
                              constant Lens *lenses   [[buffer(1)]]) {
    float2 p = in.position.xy / u.scale;          // points
    float px = 1.0 / u.scale;                     // one pixel in points
    float2 uv = p / u.viewSize;

    // Shape and the painted layer.
    int nearest;
    float d = sceneSDF(p, lenses, u.lensCount, u.merge, nearest);
    float paintH = max(paint.sample(sLin, uv).r, 0.0) * u.paintGain;

    float shadowReach = 6.0 + 40.0 * u.shadow;
    if (d > shadowReach && paintH < 0.01) discard_fragment();

    // Surface height z(p) and its gradient.
    float e = 0.75;
    int tmp;
    float hC = profile(d, u);
    float hX = profile(sceneSDF(p + float2(e, 0), lenses, u.lensCount, u.merge, tmp), u);
    float hY = profile(sceneSDF(p + float2(0, e), lenses, u.lensCount, u.merge, tmp), u);
    float2 duv = float2(e, e) / u.viewSize;
    float pX = max(paint.sample(sLin, uv + float2(duv.x, 0)).r, 0.0) * u.paintGain;
    float pY = max(paint.sample(sLin, uv + float2(0, duv.y)).r, 0.0) * u.paintGain;

    float z = u.thickness * hC + paintH;
    float2 grad = float2(u.thickness * (hX - hC) + (pX - paintH),
                         u.thickness * (hY - hC) + (pY - paintH)) / e;
    float3 n = normalize(float3(-grad, 1.0));

    // Coverage: the lens edge, antialiased, or the painted layer fading in.
    float covLens = clamp(0.5 - d / px, 0.0, 1.0);
    float covPaint = smoothstep(0.02, 0.6, paintH);
    float cov = max(covLens, covPaint);

    // Drop shadow, drawn where the glass is not.
    float4 shade = float4(0.0);
    if (u.shadow > 0.0 && d > -u.bevel) {
        int t2;
        float ds = sceneSDF(p - float2(0, 4.0 + 6.0 * u.shadow), lenses, u.lensCount, u.merge, t2);
        float a = u.shadow * 0.32 * exp(-max(ds, 0.0) / (4.0 + 18.0 * u.shadow));
        shade = float4(0, 0, 0, a);
    }
    if (cov <= 0.0) return shade;

    // Magnification toward the nearest lens centre, strongest on the plateau.
    float2 mag = float2(0);
    if (nearest >= 0 && covLens > 0.0)
        mag = (lenses[nearest].center - p) * u.magnify * hC;

    // Refraction with dispersion: one IOR per channel.
    float lod = u.frost;
    // WARP adds the non-physical push along the slope that made the original painted look; it
    // scales with dispersion so the colour fringes stay proportional.
    float2 w = -grad * u.warp;
    float2 oR, oG, oB;
    if (u.warp > 0.0) {
        oR = refractOffset(n, z, u.ior - u.dispersion) + w * (1.0 + u.dispersion * 4.0);
        oG = refractOffset(n, z, u.ior) + w;
        oB = refractOffset(n, z, u.ior + u.dispersion) + w * (1.0 - u.dispersion * 4.0);
    } else {
        // R22: measured inward pull along the outward normal of the shape's distance field
        int t3;
        float dX = sceneSDF(p + float2(0.5, 0), lenses, u.lensCount, u.merge, t3) - sceneSDF(p - float2(0.5, 0), lenses, u.lensCount, u.merge, t3);
        float dY = sceneSDF(p + float2(0, 0.5), lenses, u.lensCount, u.merge, t3) - sceneSDF(p - float2(0, 0.5), lenses, u.lensCount, u.merge, t3);
        float2 outward = normalize(float2(dX, dY) + 1e-6);
        float s = max(-d, 0.0);
        float B = max(u.bevel, 1.0);
        float pull = u.thickness * exp(-s / (0.4 * B)) * max(0.0, 1.0 - s / B);
        oG = -outward * pull;
        oR = oG * (1.0 - u.dispersion);
        oB = oG * (1.0 + u.dispersion);
    }
    float3 col;
    col.r = backdrop(screen, (p + mag + oR) / u.viewSize, lod).r;
    col.g = backdrop(screen, (p + mag + oG) / u.viewSize, lod).g;
    col.b = backdrop(screen, (p + mag + oB) / u.viewSize, lod).b;

    // Saturation.
    float lum = dot(col, float3(0.2126, 0.7152, 0.0722));
    col = max(mix(float3(lum), col, u.saturation), 0.0);
    // R22: the clear glass's measured tone (sRGB-encoded): blacks lifted to 0.0745, slope 1.043
    if (u.warp <= 0.0) col = 0.0745 + 1.043 * col;

    // Adaptive tint: lighten over dark backdrops, darken a touch over bright ones.
    float bgL = dot(screen.sample(sLin, uv, level(max(u.backdropLevels - 4.0, 0.0))).rgb,
                    float3(0.2126, 0.7152, 0.0722));
    col = mix(col, float3(bgL > 0.5 ? 0.0 : 1.0), u.tint * (bgL > 0.5 ? 0.10 : 0.16));

    // Fresnel rim and two specular lights (top-left key, bottom-right fill), as on Liquid Glass.
    // The light is a band along the rim, facing a key light at the top-left and a weaker fill at the
    // bottom-right; n.xy points outward and grows with the slope, so the band follows the bevel.
    float fres = pow(1.0 - clamp(n.z, 0.0, 1.0), 2.0);
    float s2 = length(n.xy);
    float2 dir = s2 > 1e-4 ? n.xy / s2 : float2(0);
    float2 Lk = normalize(float2(-0.6, -0.8));
    float key  = pow(max(dot(dir,  Lk), 0.0), 2.0);
    float fill = pow(max(dot(dir, -Lk), 0.0), 2.0) * 0.5;
    float band = smoothstep(0.05, 0.7, s2) * (key + fill);
    float edgeLine = smoothstep(1.6 * px + 0.6, 0.0, abs(d + 0.6)) * covLens * (0.35 + key + fill);
    if (u.warp > 0.0) {
        col += u.rim * (fres * 0.25 + band * 0.45 + edgeLine * 0.35);
    } else {
        // R22: a thin white double line inside the edge (outer 1 pt), no lights
        float sd = max(-d, 0.0);
        float a = sd < 0.25 ? 0.40 : sd < 0.5 ? 0.29 : sd < 0.75 ? 0.32 : sd < 1.0 ? 0.18 : 0.0;
        col = mix(col, float3(1.0), a * u.rim * covLens);
    }

    col = clamp(col, 0.0, 1.0);
    // Premultiplied out: glass over its own shadow.
    return float4(col * cov, cov) + shade * (1.0 - cov);
}

// ---------------------------------------------------------------- paint

struct DabOut {
    float4 position [[position]];
    float size [[point_size]];
    float intensity;
};

struct Dab { float2 p; float size; float intensity; };  // points, diameter in points

vertex DabOut vertex_brush(uint vid [[vertex_id]],
                           constant Dab *dabs [[buffer(0)]],
                           constant float2 &viewSize [[buffer(1)]],
                           constant float &texScale [[buffer(2)]]) {
    Dab b = dabs[vid];
    DabOut o;
    float2 ndc = b.p / viewSize * 2.0 - 1.0;
    o.position = float4(ndc.x, -ndc.y, 0, 1);
    o.size = b.size * texScale;
    o.intensity = b.intensity;
    return o;
}

fragment float4 fragment_brush(DabOut in [[stage_in]], float2 pc [[point_coord]]) {
    float r = length(pc - 0.5) * 2.0;
    float f = smoothstep(1.0, 0.0, r);
    f *= f;
    return float4(in.intensity * f * 0.05, 0, 0, 1);
}
