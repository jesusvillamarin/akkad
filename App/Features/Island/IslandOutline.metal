// The island card's outline while it opens or closes (`IslandOutline`): the mask its glass and
// content are seen through. Computed from the same frame as the orb's light, so the glass and
// the light move as one. Coordinates are the card's own, in points, y down.
//
// The outline is a signed distance: a rounded box (Drop, Capsule), a circle at the orb joined
// to a box by a liquid neck (Liquid bridge), or the Particles' cells, each a disc or a tile,
// merged with its neighbours. A cell is looked up from the pixel, so a pixel only ever weighs
// the nine cells around it, however many there are.

#include <metal_stdlib>

using namespace metal;

namespace outline {

/// Slots in `params`, in the order `IslandMotionLayer` writes them.
enum OutlineParam : int {
  kind = 0,      // 0 box, 1 bridge, 2 cells
  glass,         // the glass's opacity
  nearTop,       // 1 when the orb's edge of the card is its top
  boxMinX,
  boxMinY,
  boxMaxX,
  boxMaxY,
  nearRadius,
  farRadius,
  orbX,          // the bridge's circle at the orb, and its neck's thickness
  orbY,
  orbRadius,
  neck,
  columns,       // the cells' grid, from the card's top left
  rows,
  cellWidth,
  cellHeight,
  gooey,         // how far neighbouring cells merge
  dropX,         // where the bridge's neck ends: the falling drop's centre
  dropY,
  paramCount
};

inline float param(device const float *p, int n, int index) {
  return index < n ? p[index] : 0.0;
}

inline float smoothUnion(float a, float b, float k) {
  float h = max(k - abs(a - b), 0.0) / max(k, 1e-4);
  return min(a, b) - h * h * k * 0.25;
}

/// A box reaching `extent` from the origin on each axis, with corners of `radius`.
inline float roundedBox(float2 q, float2 extent, float radius) {
  float r = min(radius, min(extent.x, extent.y));
  float2 d = abs(q) - extent + r;
  return length(max(d, 0.0)) + min(max(d.x, d.y), 0.0) - r;
}

/// The box in `p`, its corners on the orb's edge rounded by the near radius.
inline float box(float2 position, device const float *p, int n) {
  float2 lo = float2(param(p, n, OutlineParam::boxMinX), param(p, n, OutlineParam::boxMinY));
  float2 hi = float2(param(p, n, OutlineParam::boxMaxX), param(p, n, OutlineParam::boxMaxY));
  float2 centre = 0.5 * (lo + hi);
  float2 extent = max(0.5 * (hi - lo), float2(0.0));
  bool upperHalf = position.y < centre.y;
  bool near = (param(p, n, OutlineParam::nearTop) > 0.5) == upperHalf;
  float radius = param(p, n, near ? OutlineParam::nearRadius : OutlineParam::farRadius);
  return roundedBox(position - centre, extent, radius);
}

/// A liquid thread from `a` to `b`, `radius` thick at its ends and half that in the middle.
inline float strand(float2 position, float2 a, float2 b, float radius) {
  float2 ab = b - a;
  float h = clamp(dot(position - a, ab) / max(dot(ab, ab), 1e-4), 0.0, 1.0);
  float thickness = radius * (1.0 - 0.5 * sin(M_PI_F * h));
  return length(position - a - h * ab) - thickness;
}

/// The cells around `position`: each a box with its half side, corner radius and offset.
inline float cells(float2 position, device const float *p, int n, device const float *c, int count) {
  int columns = int(param(p, n, OutlineParam::columns));
  int rows = int(param(p, n, OutlineParam::rows));
  float2 cell = float2(param(p, n, OutlineParam::cellWidth), param(p, n, OutlineParam::cellHeight));
  float gooey = param(p, n, OutlineParam::gooey);
  int2 at = int2(floor(position / cell));
  float d = 1e5;
  for (int dy = -1; dy <= 1; dy++) {
    for (int dx = -1; dx <= 1; dx++) {
      int2 index = at + int2(dx, dy);
      if (index.x < 0 || index.y < 0 || index.x >= columns || index.y >= rows) {
        continue;
      }
      int base = (index.y * columns + index.x) * 4;
      if (base + 3 >= count) {
        continue;
      }
      float side = c[base];
      if (side <= 0.0) {
        continue;
      }
      float2 centre = (float2(index) + 0.5) * cell + float2(c[base + 2], c[base + 3]);
      float di = roundedBox(position - centre, float2(side), c[base + 1]);
      d = smoothUnion(d, di, gooey);
    }
  }
  return d;
}

}  // namespace outline

[[ stitchable ]] half4 islandOutline(float2 position, half4 color, device const float *params,
                                     int count, device const float *cellData, int cellCount) {
  using namespace outline;
  int kind = int(param(params, count, OutlineParam::kind));
  float d;
  if (kind == 2) {
    d = cells(position, params, count, cellData, cellCount);
  } else {
    d = box(position, params, count);
    if (kind == 1) {
      // The orb's blob, the thread and the drop (or the card it spreads into), melted together.
      float2 orb = float2(param(params, count, OutlineParam::orbX), param(params, count, OutlineParam::orbY));
      float2 drop = float2(param(params, count, OutlineParam::dropX), param(params, count, OutlineParam::dropY));
      float circle = length(position - orb) - param(params, count, OutlineParam::orbRadius);
      d = smoothUnion(d, circle, 14.0);
      float neck = param(params, count, OutlineParam::neck);
      if (neck > 0.0) {
        d = smoothUnion(d, strand(position, orb, drop, neck), 14.0);
      }
    }
  }
  // Half a point of softness, so the outline is smooth at any scale.
  float alpha = clamp(0.5 - d, 0.0, 1.0) * param(params, count, OutlineParam::glass);
  return half4(half(alpha));
}
