// The island's orb: a few glowing drops at rest, a glowing wave while someone speaks, and a
// continuous morph between them. One SwiftUI colour effect; every clock and morph value is
// computed in Swift (`OrbMotion`) and arrives in `params`, so the shader is a pure function
// of the pixel and the frame.
//
// Coordinates are in units of the orb's radius, centred, y down. The view draws the effect
// on a canvas larger than the orb (`OrbParam::extent` radii from the centre), so the glow has
// room and fades out before the canvas edge.
//
// Output is premultiplied: the light's colour, with an alpha taken from its brightness (so it
// reads on a white page too), over a faint dark halo that hugs the shapes.
//
// Two entry points share every line of the drawing. `akkadOrb` is the resting orb, and costs
// what it always has. `akkadOrbInMotion` draws the orb while the island's card opens or closes
// (`IslandTransitionFrame`): the drops boil, shrink, swell, tremble and burst, and the
// particles of the Particles style are melted into them, so the orb, its particles and the
// light they bring to the card are one liquid.

#include <metal_stdlib>

using namespace metal;

namespace orb {

/// Slots in `params`, in the order `OrbView` writes them.
enum OrbParam : int {
  extent = 0,     // the canvas half-size, in orb radii
  drift,          // the drops' clock, seconds
  wave,           // the wave's clock
  gather,         // 0 drops apart … 1 one drop
  anchor,         // the gathered drop's x
  stretch,        // 0 round drop … 1 thin line
  open,           // 0 flat line … 1 live wave
  sweep,          // the highlight's place along the line, 0 left … 1 right
  glint,          // the highlight's strength
  level,          // the speaker's voice, 0…1
  low,
  mid,
  high,
  tint,           // 0 the other person's colours … 1 the user's
  attention,      // amber drops
  working,        // thinking: brighter drops
  dim,            // paused
  pulse,          // attention's breath, 0…1
  halo,           // the dark halo's strength (contrast on light backgrounds)
  lineHalf,       // half the line's length
  dropRadius,     // the gathered drop's radius
  paramCount,
  // `akkadOrbInMotion` only, after the morph's:
  centreX = paramCount,  // the orb's centre on the canvas, points
  centreY,
  unit,           // the orb's radius, points
  reach,          // 0 the resting orb's square … 1 the whole canvas
  boil,           // each drop boiling on its own
  boilClock,      // the boil's and the tremble's clock, seconds
  shrink,         // the drops' size while they give their light away
  swell,          // the gathered drop's size over its resting size
  tremble,        // the gathered drop trembling as it fills
  burst,          // the drops thrown past their ring
  gain,           // brightness over the resting brightness
  sparkRadius,    // a ring of sparks: its radius and strength
  sparkAlpha,
  edge,           // the light fades past this height (the menu bar at the notch)
  restExtent,     // the resting canvas's half-size, and the circle it is clipped to
  restClip,
  particleGain,   // the particles' light away from the drops, over the drops' brightness
  motionCount
};

/// How the drops move during an open or close. All zero (and `shrink`, `swell` one) at rest.
struct Motion {
  float boil;
  float clock;
  float shrink;
  float swell;
  float tremble;
  float burst;
};

constant int dropCount = 6;
/// Half the thickness of the thin line, at its middle.
constant float lineThickness = 0.045;

inline float param(device const float *params, int count, int index) {
  return index < count ? params[index] : 0.0;
}

/// A smooth union of two distances (a polynomial blend over `k`).
inline float smoothUnion(float a, float b, float k) {
  float h = max(k - abs(a - b), 0.0) / k;
  return min(a, b) - h * h * k * 0.25;
}

/// The distance to a drop stretched to half-extents `axes` (x long, y thin): a segment along
/// x with a radius that tapers toward its ends, so a long thin drop has pointed ends. Round
/// when the two extents are equal. Exact around the ends, close enough elsewhere for a glow.
inline float stretchedDistance(float2 q, float2 axes) {
  float reach = max(axes.x - axes.y, 0.0);
  float along = clamp(q.x, -reach, reach);
  float taper = sqrt(max(1.0 - (along * along) / (axes.x * axes.x), 0.0));
  return length(q - float2(along, 0.0)) - axes.y * taper;
}

/// The drop's resting place at time `t`: evenly spaced on a wide ring that turns as one, each
/// drop with a small sway and breathing of its own, so there is always clear room between them.
inline float2 dropCentre(int i, float t) {
  float fi = float(i);
  float angle = fi * 1.0472 + t * 0.24 + 0.13 * sin(t * (0.31 + 0.04 * fi) + fi * 2.3);
  float radius = 0.66 + 0.02 * sin(fi * 1.7 + 0.4) + 0.05 * sin(t * (0.29 + 0.05 * fi) + fi * 2.1);
  return radius * float2(cos(angle), sin(angle) * 0.96);
}

inline float dropSize(int i) {
  return 0.17 + 0.065 * fract(float(i) * 0.437 + 0.21);
}

/// The drops' scene: each drop drawn toward the anchor as they gather, then all of them
/// stretched into the one line. `Moving` adds the open/close motion; the resting orb is
/// compiled without it.
template <bool Moving>
inline float dropsDistance(float2 u, device const float *p, int n, Motion m) {
  float t = param(p, n, OrbParam::drift);
  float g = param(p, n, OrbParam::gather);
  float s = param(p, n, OrbParam::stretch);
  float rG = param(p, n, OrbParam::dropRadius);
  float halfLength = param(p, n, OrbParam::lineHalf);
  float2 anchor = float2(param(p, n, OrbParam::anchor), 0.0);
  // Merge softly when apart; barely at all once gathered, so the one drop doesn't swell.
  float k = 0.14 * (1.0 - 0.85 * g);
  float d = 1e5;
  for (int i = 0; i < dropCount; i++) {
    float2 c;
    float r;
    float wobble = 1.0;
    if (Moving) {
      // Each drop boils on its own: it jitters, pulses and wobbles out of step with the others.
      // Kept in step with `OrbDrops.boiled`, which buds the particles from these edges.
      float fi = float(i);
      float bc = m.clock;
      c = mix(dropCentre(i, t) * (1.0 + m.burst), anchor, g);
      c += m.boil * 0.06 * float2(sin(bc * (13.0 + fi) + fi * 1.7), cos(bc * (11.0 + 1.6 * fi) + fi));
      r = mix(dropSize(i) * m.shrink * (1.0 + m.boil * 0.16 * sin(bc * (9.0 + 1.3 * fi) + fi * 2.0)),
              rG * m.swell, g);
      float2 q = u - c;
      float around = atan2(q.y, q.x);
      wobble += m.boil * 0.12 * sin(5.0 * around + bc * (6.0 + fi))
        + m.tremble * 0.06 * sin(3.0 * around + bc * 70.0 + fi * 1.3);
    } else {
      c = mix(dropCentre(i, t), anchor, g);
      r = mix(dropSize(i), rG, g);
    }
    r *= wobble;
    float2 axes = float2(mix(r, halfLength, s), mix(r, lineThickness, s));
    float di = stretchedDistance(u - c, axes);
    d = i == 0 ? di : smoothUnion(d, di, k);
  }
  return d;
}

/// A blurred drop: full light across its middle, fading smoothly past its edge, with no
/// outline and no separate glow ring.
inline float softDrop(float d) {
  float x = max(d + 0.10, 0.0) / 0.2;
  return exp(-1.6 * x * x);
}

/// How much light a shape gives at distance `d`: an emissive body brightening toward its
/// middle, a tight glow and a softer one. `pixel` is one pixel in orb radii.
inline float emission(float d, float pixel) {
  float body = 1.0 - smoothstep(-pixel - 0.015, pixel + 0.015, d);
  float inner = clamp(-d / 0.12, 0.0, 1.0);
  float outside = max(d, 0.0);
  float glow = 0.5 * exp(-outside / 0.05) + 0.14 * exp(-outside / 0.15);
  // The glow ends: an endless faint tail reads as a disc behind the orb on a light page.
  glow *= 1.0 - smoothstep(0.16, 0.4, outside);
  return body * (0.78 + 0.3 * inner) + (1.0 - body) * glow;
}

/// The wave's four strands, each a hue: the other person's cool spectrum, the user's warm
/// one. Together they add up to a near-white, so where they overlap (and on the flat line)
/// the light is white.
inline float3 strandColour(int j, float tint) {
  float3 them[4] = {
    float3(0.30, 0.52, 1.00),  // blue
    float3(0.72, 0.34, 1.00),  // violet
    float3(1.00, 0.46, 0.62),  // pink
    float3(0.40, 1.00, 0.70),  // mint
  };
  float3 me[4] = {
    float3(1.00, 0.36, 0.30),  // coral
    float3(1.00, 0.30, 0.58),  // pink
    float3(1.00, 0.62, 0.20),  // amber
    float3(1.00, 0.46, 0.42),  // rose
  };
  return mix(them[j], me[j], tint);
}

/// The wave: strands over the line, each a softly filled lobe from the centre line out to its
/// curve, brightest toward the curve.
inline float3 waveLight(float2 u, float pixel, device const float *p, int n) {
  float halfLength = param(p, n, OrbParam::lineHalf);
  float open = param(p, n, OrbParam::open);
  float clock = param(p, n, OrbParam::wave);
  float level = param(p, n, OrbParam::level);
  float low = param(p, n, OrbParam::low);
  float mid = param(p, n, OrbParam::mid);
  float high = param(p, n, OrbParam::high);
  float tint = param(p, n, OrbParam::tint);

  float x = u.x / halfLength;
  float across = max(1.0 - x * x, 0.0);
  // The height tapers to nothing at both ends, and so does the light.
  float envelope = across * sqrt(across);
  float fade = sqrt(across);
  // The line's own thickness: the same profile as the stretched drop.
  float thickness = lineThickness * sqrt(across);
  // The voice's body lifts the wave; silence flattens it toward the line.
  float height = open * (0.05 + 0.68 * mix(level, low, 0.55));
  // Mid spreads the strands apart; high adds a quick shimmer.
  float spread = 0.45 + 1.7 * mid;
  float shimmer = 0.12 * high;

  // A soft aura behind the strands, lens-shaped, as tall as the wave: the glow's body.
  float auraHeight = 0.05 + 0.5 * height * envelope;
  float3 aura = 0.25 * (strandColour(0, tint) + strandColour(1, tint) + strandColour(2, tint)
    + strandColour(3, tint));
  float reach = max(exp(-abs(u.y) / auraHeight) - 0.12, 0.0) / 0.88;
  float3 light = aura * 0.32 * open * fade * reach;
  for (int j = 0; j < 4; j++) {
    float fj = float(j);
    float phase = fj * spread + fj * fj * 0.21;
    float curve = 0.72 * sin(u.x * (2.6 + 0.35 * fj) + clock * (1.6 + 0.3 * fj) + phase)
      + 0.28 * sin(u.x * (4.3 - 0.4 * fj) - clock * (2.2 + 0.25 * fj) + 1.7 * fj)
      + shimmer * sin(u.x * 11.0 + clock * 9.0 + fj * 2.4);
    float y = height * envelope * curve;
    // The curve itself: a bright band that is the whole line when flat (so the flat wave is
    // the stretched drop) and gives way to the lobes as the wave opens.
    float edge = abs(u.y - y) - thickness * (1.0 - 0.45 * open);
    float edgeWeight = mix(0.5, 0.2, open);
    // The lobe between the centre line and the curve, filled with soft edges. It is brightest
    // near the centre line, where the strands' lobes overlap and add up to white, and keeps
    // its own hue toward the curve.
    float side = y >= 0.0 ? 1.0 : -1.0;
    float lobe = max(-u.y * side, u.y * side - abs(y));
    float depth = clamp(u.y * side / max(abs(y), 1e-4), 0.0, 1.0);
    float fill = (1.0 - smoothstep(-0.11, 0.11, lobe)) * (0.5 + 0.5 * (1.0 - depth));
    fill *= smoothstep(0.0, 0.07, abs(y));
    float strand = (edgeWeight * emission(edge, pixel) + 1.0 * fill) * fade;
    light += strand * strandColour(j, tint) * 0.5;
  }
  return light;
}

/// The drops' colour: near-white with a cool tint at rest, amber for attention, and (while
/// the light drains from the line and blooms back into drops) the speaker's colour.
inline float3 dropsColour(device const float *p, int n) {
  float3 rest = float3(0.52, 0.71, 1.0);
  float3 amber = float3(1.0, 0.64, 0.16);
  float tint = param(p, n, OrbParam::tint);
  float3 speaker = mix(float3(0.74, 0.78, 1.0), float3(1.0, 0.62, 0.55), tint);
  float carried = param(p, n, OrbParam::sweep) * param(p, n, OrbParam::gather);
  float3 colour = mix(rest, amber, param(p, n, OrbParam::attention));
  return mix(colour, speaker, 0.7 * carried);
}

/// The orb's light at `u` (orb radii from its centre), before it becomes a colour. Moving, the
/// particles' distance `dP` is melted into the drops'. `nearDrops` false skips the drops and
/// the wave, for the parts of a large canvas they can't reach.
template <bool Moving>
inline float3 orbLight(float2 u, float pixel, device const float *p, int n, Motion m, float dP,
                       bool nearDrops) {
  float open = param(p, n, OrbParam::open);
  float gather = param(p, n, OrbParam::gather);
  float working = param(p, n, OrbParam::working);

  // The drops: soft blurred blobs of light.
  float dD = nearDrops ? dropsDistance<Moving>(u, p, n, m) : 1e5;
  // Particles near a drop melt into it through a liquid neck, and into each other.
  float dG = Moving ? smoothUnion(dD, dP, 0.3) : dD;
  // Stretched into the line it is crisp again, as the wave's strands are.
  float crisp = smoothstep(0.0, 0.5, param(p, n, OrbParam::stretch));
  float3 colour = dropsColour(p, n);
  float3 drops = float3(mix(softDrop(dG), emission(dG, pixel), crisp));
  drops *= colour;
  // Resting drops are dim; gathering concentrates the light into one bright drop (brighter
  // still when thinking), and the line it stretches into keeps that light.
  drops *= 0.88 * (1.0 + 0.7 * gather) * (1.0 + 0.3 * working);
  if (Moving) {
    // Where the particles' light is nearer than the drops' it takes their own brightness,
    // blended over a wide band so the neck between them shows no edge.
    float own = smoothstep(-0.2, 0.2, dD - dP);
    drops *= mix(1.0, param(p, n, OrbParam::particleGain), own);
  }

  // The wave takes over once the line starts to open (until then the two are the same line).
  float blend = smoothstep(0.0, 0.18, open);
  float3 light = drops;
  if (blend > 0.0) {
    float3 wave = nearDrops ? waveLight(u, pixel, p, n) : float3(0.0);
    light = mix(drops, wave, blend);
    // Particles leaving or reaching a voice's wave still show, in the drops' light.
    if (Moving) {
      light += blend * softDrop(dP) * colour * 0.88;
    }
  }

  // The highlight running along the line, and the light it gathers at the end.
  float glint = param(p, n, OrbParam::glint);
  if (glint > 0.0) {
    float halfLength = param(p, n, OrbParam::lineHalf);
    float spot = halfLength - param(p, n, OrbParam::dropRadius);
    float at = mix(-0.7 * halfLength, spot, param(p, n, OrbParam::sweep));
    float along = (u.x - at) / 0.2;
    light *= 1.0 + 1.6 * glint * exp(-along * along) * exp(-abs(u.y) / 0.12);
  }

  // Overall brightness: dim when paused, a slow breath for attention, bright when thinking.
  float attention = param(p, n, OrbParam::attention);
  float pulse = param(p, n, OrbParam::pulse);
  float brightness = 1.0 - 0.25 * param(p, n, OrbParam::dim);
  brightness *= 1.0 - attention * 0.35 * (1.0 - pulse);
  return light * brightness;
}

/// Light to premultiplied colour: a soft shoulder, alpha from the brightest channel, over the
/// faint dark halo. `window` fades it all out.
inline half4 toColour(float3 light, device const float *p, int n, float window) {
  float3 colour = 1.0 - exp(-1.8 * light);
  float alpha = max(colour.r, max(colour.g, colour.b));
  // A faint dark halo hugging the light, under it: invisible on dark backgrounds, an outline
  // on light ones. It follows the glow (not the shapes' distance), so it never outlasts it.
  float glow = dot(light, float3(0.3, 0.5, 0.2));
  // Nothing at all where the glow is all but gone: the halo stays near the light instead of
  // tinting (and catching clicks on) the whole canvas.
  float halo = param(p, n, OrbParam::halo) * min(glow * 3.0, 1.0) * smoothstep(0.004, 0.02, glow);
  alpha = alpha + (1.0 - alpha) * halo;
  return half4(half3(colour * window), half(alpha * window));
}

/// The resting orb at `position` (points from the canvas's top left), premultiplied.
inline half4 shade(float2 position, float2 size, device const float *p, int n) {
  float extent = max(param(p, n, OrbParam::extent), 1.0);
  float unit = 0.5 * min(size.x, size.y) / extent;
  float2 u = (position - 0.5 * size) / unit;
  float pixel = 1.0 / unit;
  Motion still = Motion{0.0, 0.0, 1.0, 1.0, 0.0, 0.0};
  float3 light = orbLight<false>(u, pixel, p, n, still, 1e5, true);
  // Fade everything out before the canvas edge, so nothing is ever clipped.
  float window = 1.0 - smoothstep(extent * 0.84, extent * 0.99, length(u));
  return toColour(light, p, n, window);
}

/// The orb while the card opens or closes, on a canvas that may be much larger than the orb
/// (it covers the card), with the particles in `lights` (x, y, radius triples in orb radii
/// from the orb's centre). The same as `shade` when nothing moves and `reach` is 0.
inline half4 shadeInMotion(float2 position, device const float *p, int n,
                           device const float *lights, int count) {
  float unit = max(param(p, n, OrbParam::unit), 1.0);
  float2 centre = float2(param(p, n, OrbParam::centreX), param(p, n, OrbParam::centreY));
  float2 u = (position - centre) / unit;
  float pixel = 1.0 / unit;
  Motion m = Motion{
    param(p, n, OrbParam::boil), param(p, n, OrbParam::boilClock),
    param(p, n, OrbParam::shrink), param(p, n, OrbParam::swell),
    param(p, n, OrbParam::tremble), param(p, n, OrbParam::burst)};
  float reach = param(p, n, OrbParam::reach);
  float distance = length(u);

  // The particles, merged into one liquid. A light too far from this pixel to change the
  // union is skipped before its square root.
  float dP = 1e5;
  for (int j = 0; j + 2 < count; j += 3) {
    float2 q = u - float2(lights[j], lights[j + 1]);
    float r = lights[j + 2];
    float limit = r + 0.5;
    if (dot(q, q) > limit * limit) {
      continue;
    }
    float di = length(q) - r;
    if (di < dP + 0.3) {
      dP = smoothUnion(dP, di, 0.3);
    }
  }

  // The drops and the wave only reach so far from the orb, thrown out or not.
  bool nearDrops = distance < 2.2 + 1.2 * m.burst;
  float3 light = orbLight<true>(u, pixel, p, n, m, dP, nearDrops);

  // A burst's ring of sparks: the nearest of eighteen soft points.
  float sparkAlpha = param(p, n, OrbParam::sparkAlpha);
  if (sparkAlpha > 0.0) {
    float sector = 2.0 * M_PI_F / 18.0;
    float k = round((atan2(u.y, u.x) - 0.2) / sector);
    float a = k * sector + 0.2;
    float2 spark = param(p, n, OrbParam::sparkRadius) * float2(cos(a), sin(a));
    float size = 0.07 * (0.4 + 0.6 * sparkAlpha);
    float2 q = (u - spark) / size;
    light += sparkAlpha * exp(-dot(q, q)) * float3(0.72, 0.88, 1.0);
  }
  light *= param(p, n, OrbParam::gain);

  // At the notch the light fades out before the menu bar.
  float edge = param(p, n, OrbParam::edge);
  light *= mix(1.0, smoothstep(edge - 0.1, edge + 0.15, u.y), reach);

  // At reach 0 this is the resting canvas: the same fade toward its edge and the same circle
  // it is clipped to, so the orb looks the same the frame before and the frame after.
  float extent = mix(param(p, n, OrbParam::restExtent), 1e3, reach);
  float window = 1.0 - smoothstep(extent * 0.84, extent * 0.99, distance);
  float clip = mix(param(p, n, OrbParam::restClip), 1e3, reach);
  window *= clamp((clip - distance) / pixel + 0.5, 0.0, 1.0);
  return toColour(light, p, n, window);
}

}  // namespace orb

[[ stitchable ]] half4 akkadOrb(float2 position, half4 color, float2 size,
                                device const float *params, int count) {
  return orb::shade(position, size, params, count);
}

[[ stitchable ]] half4 akkadOrbInMotion(float2 position, half4 color, device const float *params,
                                        int count, device const float *lights, int lightCount) {
  return orb::shadeInMotion(position, params, count, lights, lightCount);
}
