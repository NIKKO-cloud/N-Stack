#include <metal_stdlib>
using namespace metal;

struct DetailSensor {
    float4 black, span, shot, read, white;
};
using Plane = texture2d<float, access::sample>;
constexpr sampler detailSampler(coord::pixel, address::clamp_to_edge, filter::linear);
static float4 samplePlane(Plane img, float2 p) { return img.sample(detailSampler, p + 0.5f); }
static bool interior(Plane img, float2 p, float radius) {
    return all(p >= radius) && all(p < float2(img.get_width(), img.get_height()) - radius - 1);
}
static float2 center(uint2 gid, int4 grid) { return float2(gid + 1) * grid.z - float2(grid.xy) / 2; }
static float variance(float2 model, float signal) { return max(1e-12f, model.x * max(0.0f, signal) + model.y); }

kernel void detailLuma(texture2d<uint, access::read> raw [[texture(0)]],
                       texture2d<float, access::write> output [[texture(1)]],
                       constant DetailSensor &s [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {
    uint2 p = gid * 2;
    float4 v(raw.read(p).x, raw.read(p + uint2(1, 0)).x, raw.read(p + uint2(0, 1)).x, raw.read(p + 1).x);
    output.write(float4(dot((v - s.black) / s.span, float4(0.25f)), all(v < s.white - 2), 0, 0), gid);
}
kernel void detailGradients(texture2d<float, access::read> light [[texture(0)]],
                            texture2d<float, access::write> output [[texture(1)]],
                            uint2 gid [[thread_position_in_grid]]) {
    float3 value = 0;
    float valid = 1;
    for (int y = -1; y <= 1; ++y)
        for (int x = -1; x <= 1; ++x) {
            uint2 p =
                uint2(clamp(int2(gid) + int2(x, y), int2(0), int2(light.get_width(), light.get_height()) - 1));
            float2 v = light.read(p).xy;
            float wx = x == 0 ? 2 : 1, wy = y == 0 ? 2 : 1;
            value += v.x * float3(wx * wy / 16, x * wy / 8, y * wx / 8);
            valid = min(valid, v.y);
        }
    output.write(float4(value, valid), gid);
}

static float3 fit(Plane a, Plane b, float2 pa, float2 pb, float var);

// Keep the closest distinct match over the local +/-8 Bayer-cell search window.
// The same rival is checked on the actual comparison capture after fitting.
kernel void detailFeatures(Plane anchor [[texture(0)]], texture2d<float, access::write> out [[texture(1)]],
                           constant int4 &grid [[buffer(0)]], constant float2 &noise [[buffer(1)]],
                           uint2 gid [[thread_position_in_grid]]) {
    out.write(float4(0), gid);
    float2 p = center(gid, grid);
    if (!interior(anchor, p, 16)) return;
    float3 tensor = 0;
    float2 gsum = 0;
    float signal = 0;
    float samples[25];
    for (int y = 0; y < 5; ++y)
        for (int x = 0; x < 5; ++x) {
            float4 v = samplePlane(anchor, p + float2(x - 2, y - 2) * 3);
            if (v.w < 0.999f) return;
            samples[y * 5 + x] = v.x;
            signal += v.x;
            gsum += v.yz;
            tensor += float3(v.y * v.y, v.y * v.z, v.z * v.z);
        }
    tensor = tensor / 25 - float3(gsum.x * gsum.x, gsum.x * gsum.y, gsum.y * gsum.y) / 625;
    float small = 0.5f * (tensor.x + tensor.z - length(float2(tensor.x - tensor.z, 2 * tensor.y)));
    float var = variance(noise, signal / 25);
    if (small < max(0.3f * var, 0.025f * (tensor.x + tensor.z))) return;
    float best = 1e20f;
    int2 rival = 0;
    for (int dy = -8; dy <= 8; ++dy)
        for (int dx = -8; dx <= 8; ++dx) {
            if (max(abs(dx), abs(dy)) < 2) continue;
            float cost = 0;
            for (int j = 0; j < 25 && cost < best; ++j) {
                float4 v = samplePlane(anchor, p + float2(dx, dy) + float2(j % 5 - 2, j / 5 - 2) * 3);
                float d = v.x - samples[j];
                cost += v.w < 0.999f ? 1e20f : d * d;
            }
            if (cost < 25 * 2.5f * var) return;
            if (cost < best) {
                best = cost;
                rival = int2(dx, dy);
            }
        }
    float2 other = float2(rival);
    // A textile need not repeat at an integer Bayer pitch. Test the strongest
    // plausible rival at subpixel precision as well.
    if (best / 25 < 10 * var + 0.55f * (tensor.x + tensor.z)) {
        float3 sub = fit(anchor, anchor, p, p + other, 2 * var);
        if (sub.z > 0 && length(other + sub.xy) >= 1.5f) {
            other += sub.xy;
            float cost = 0;
            for (int j = 0; j < 25; ++j) {
                float2 off = float2(j % 5 - 2, j / 5 - 2) * 3;
                float4 a = samplePlane(anchor, p + off - sub.xy / 2),
                       b = samplePlane(anchor, p + off + other - sub.xy / 2);
                if (min(a.w, b.w) < 0.999f) {
                    cost = 1e20f;
                    break;
                }
                cost += (a.x - b.x) * (a.x - b.x);
            }
            if (cost < 25 * 2.5f * var) return;
        }
    }
    out.write(float4(other, min(100.0f, small / var), 1), gid);
}

// A symmetric robust Lucas-Kanade fit. Coordinates refer to the actual RAW
// positions in each frame, so the return value is a residual in Bayer cells.
static float3 fit(Plane a, Plane b, float2 pa, float2 pb, float var) {
    float2 delta = 0;
    float strength = 0;
    for (int iter = 0; iter < 3; ++iter) {
        float3 h = 0;
        float2 rhs = 0, gs = 0;
        float rs = 0, ws = 0;
        for (int y = -6; y <= 6; y += 2)
            for (int x = -6; x <= 6; x += 2) {
                float4 u = samplePlane(a, pa + float2(x, y) - delta / 2);
                float4 v = samplePlane(b, pb + float2(x, y) + delta / 2);
                if (min(u.w, v.w) < 0.999f) continue;
                float2 g = (u.yz + v.yz) / 2;
                float r = v.x - u.x, w = min(1.0f, 1.5f * sqrt(var) / max(1e-7f, abs(r)));
                h += w * float3(g.x * g.x, g.x * g.y, g.y * g.y);
                rhs += w * g * r;
                gs += w * g;
                rs += w * r;
                ws += w;
            }
        if (ws < 12) return 0;
        h -= float3(gs.x * gs.x, gs.x * gs.y, gs.y * gs.y) / ws;
        rhs -= gs * rs / ws;
        float ev = 0.5f * (h.x + h.z - length(float2(h.x - h.z, 2 * h.y)));
        if (ev < max(0.16f * var * ws, 0.02f * (h.x + h.z))) return 0;
        strength = ev / var;
        float det = h.x * h.z - h.y * h.y;
        if (det <= 0) return 0;
        delta -= clamp(float2(h.z * rhs.x - h.y * rhs.y, h.x * rhs.y - h.y * rhs.x) / det, -0.5f, 0.5f);
        if (any(abs(delta) > 0.8f)) return 0;
    }
    return float3(delta, min(strength, 10000.0f));
}

kernel void detailDirect(Plane anchor [[texture(0)]], Plane src [[texture(1)]],
                         texture2d<float, access::read> features [[texture(2)]],
                         texture2d<int, access::read> coarse [[texture(3)]],
                         texture2d<float, access::write> out [[texture(4)]], constant int4 &grid [[buffer(0)]],
                         constant float2 &noise [[buffer(1)]], uint2 gid [[thread_position_in_grid]]) {
    out.write(float4(0), gid);
    float4 info = features.read(gid);
    if (info.w == 0) return;
    int2 shift = coarse.read(gid).xy;
    float2 p = center(gid, grid), q = p + float2(shift);
    if (!interior(src, q, 16)) return;
    int similar = 0;
    for (int y = -1; y <= 1; ++y)
        for (int x = -1; x <= 1; ++x) {
            uint2 k = uint2(
                clamp(int2(gid) + int2(x, y), int2(0), int2(coarse.get_width(), coarse.get_height()) - 1));
            similar += all(abs(coarse.read(k).xy - shift) <= 1);
        }
    if (similar < 7) return;
    float var = variance(noise, samplePlane(anchor, p).x);
    float3 d = fit(anchor, src, p, q, var);
    if (d.z <= 0) return;
    // Odd locations are separate from the fit. The outer ring checks agreement
    // with the nearby background, including areas exposed by a moving edge.
    float score = 0, alt = 0, ring = 0;
    int count = 0, outside = 0;
    for (int y = -2; y <= 2; ++y)
        for (int x = -2; x <= 2; ++x) {
            float2 offset = float2(2 * x + 1, 2 * y + 1);
            float4 a = samplePlane(anchor, p + offset), b = samplePlane(src, q + d.xy + offset);
            float4 rival = samplePlane(src, q + d.xy + offset + info.xy);
            if (min(a.w, b.w) < 0.999f) continue;
            score += min(36.0f, (a.x - b.x) * (a.x - b.x) / var);
            alt += rival.w < 0.999f ? 36 : min(36.0f, (a.x - rival.x) * (a.x - rival.x) / var);
            ++count;
            if (max(abs(x), abs(y)) == 2) {
                float4 ar = samplePlane(anchor, p + float2(x, y) * 5),
                       br = samplePlane(src, q + d.xy + float2(x, y) * 5);
                if (min(ar.w, br.w) < 0.999f) continue;
                ring += min(36.0f, (ar.x - br.x) * (ar.x - br.x) / var);
                ++outside;
            }
        }
    if (count < 20 || outside < 12 || score > 3.5f * count || alt < 1.5f * score + 0.8f * count ||
        ring > 4 * outside)
        return;
    out.write(float4(float2(shift) + d.xy, d.z, 1), gid);
}

kernel void detailTriangle(Plane witness [[texture(0)]], Plane src [[texture(1)]],
                           texture2d<float, access::read> wfield [[texture(2)]],
                           texture2d<float, access::read> direct [[texture(3)]],
                           texture2d<float, access::write> out [[texture(4)]],
                           constant int4 &grid [[buffer(0)]], constant float2 &noise [[buffer(1)]],
                           uint2 gid [[thread_position_in_grid]]) {
    out.write(float4(0), gid);
    float4 w = wfield.read(gid), d = direct.read(gid);
    if (min(w.w, d.w) == 0) return;
    float2 p = center(gid, grid);
    float var = variance(noise, samplePlane(witness, p + w.xy).x);
    float3 closure = fit(witness, src, p + w.xy, p + d.xy, var);
    if (closure.z <= 0 || length(closure.xy) > 0.28f) return;
    float indirect = 1 / (1 / w.z + 1 / closure.z);
    out.write(float4(d.xy + closure.xy * indirect / (indirect + d.z), indirect + d.z, 1), gid);
}

// The RGBA input packs the four physical CFA phases. All interpolation and
// validation below operate on each phase independently.
static float4 cubicWeights(float t) {
    return float4(-0.5f * t + t * t - 0.5f * t * t * t, 1 - 2.5f * t * t + 1.5f * t * t * t,
                  0.5f * t + 2 * t * t - 1.5f * t * t * t, -0.5f * t * t + 0.5f * t * t * t);
}
static float4 resampled(texture2d<float, access::read> img, float2 p) {
    int2 q = int2(floor(p));
    float2 t = fract(p);
    float4 wx = cubicWeights(t.x), wy = cubicWeights(t.y), value = 0;
    float4 low = INFINITY, high = -INFINITY;
    for (int y = 0; y < 4; ++y)
        for (int x = 0; x < 4; ++x) {
            float4 v = img.read(uint2(q + int2(x - 1, y - 1)));
            value += wx[x] * wy[y] * v;
            low = min(low, v);
            high = max(high, v);
        }
    return clamp(value, low, high);
}
kernel void detailBlocks(texture2d<float, access::read> ref [[texture(0)]],
                         texture2d<float, access::read> src [[texture(1)]],
                         texture2d<float, access::read> map [[texture(2)]],
                         texture2d<int, access::read> coarse [[texture(3)]],
                         texture2d<float, access::write> out [[texture(4)]], constant int4 &grid [[buffer(0)]],
                         constant int4 &geo [[buffer(1)]], constant int2 &sensorSize [[buffer(2)]],
                         constant float4 &anchorWhite [[buffer(3)]], constant float4 &sourceWhite [[buffer(4)]],
                         uint2 gid [[thread_position_in_grid]]) {
    out.write(float4(0), gid);
    int2 pixel = int2(gid) * 8;
    if (any(pixel < 2) || any(pixel + 10 >= int2(src.get_width(), src.get_height()))) return;
    int2 raw = pixel * 2 + geo.zw;
    int2 node = int2(round((float2(raw) + 7.5f + float2(grid.xy - geo.xy)) / (2 * grid.z) - 1));
    int2 size = int2(map.get_width(), map.get_height());
    if (any(node < 0) || any(node >= size)) return;
    float4 prior = map.read(uint2(node));
    if (prior.w == 0) return;
    // Independent, spatially separated nodes must corroborate the local track.
    int agree = 0, disagree = 0;
    for (int y = -2; y <= 2; y += 2)
        for (int x = -2; x <= 2; x += 2) {
            if (x == 0 && y == 0) continue;
            int2 n = node + int2(x, y);
            if (any(n < 0) || any(n >= size)) continue;
            float4 v = map.read(uint2(n));
            if (v.w > 0) {
                if (length(v.xy - prior.xy) < 0.6f)
                    ++agree;
                else
                    ++disagree;
            }
        }
    if (agree < 2 || agree <= disagree) return;
    // Only use a residual on an unmixed warp, including the cubic footprint.
    int2 lo = int2(floor((float2(raw - 4) + 0.5f) / (2 * grid.z) - 1));
    int2 hi = int2(ceil((float2(raw + 19) + 0.5f) / (2 * grid.z) - 1));
    lo = clamp(lo, int2(0), size - 1);
    hi = clamp(hi, int2(0), size - 1);
    int2 base = coarse.read(uint2(lo)).xy;
    for (int y = lo.y; y <= hi.y; ++y)
        for (int x = lo.x; x <= hi.x; ++x)
            if (any(coarse.read(uint2(x, y)).xy != base)) return;
    int2 origin = raw - geo.xy, donor = origin + 2 * base;
    if (any(origin < 0) || any(origin + 15 >= sensorSize) || any(donor < 4) || any(donor + 19 >= sensorSize))
        return;
    float2 delta = prior.xy - float2(base);
    if (any(abs(delta) > 0.75f) || length(delta) < max(0.065f, 1.5f * rsqrt(prior.z))) return;
    // Padding may place a different Bayer phase at packed channel zero.
    uint phase = uint((origin.x & 1) + 2 * (origin.y & 1));
    float4 wa, wb;
    for (uint c = 0; c < 4; ++c) {
        wa[c] = anchorWhite[c ^ phase];
        wb[c] = sourceWhite[c ^ phase];
    }
    for (int y = -2; y < 10; ++y)
        for (int x = -2; x < 10; ++x) {
            uint2 pos = uint2(pixel + int2(x, y));
            if (any(src.read(pos) >= wb)) return;
            if (x >= 0 && x < 8 && y >= 0 && y < 8 && any(ref.read(pos) >= wa)) return;
        }
    // Validate the predicted shift on this particular FFT tile before moving
    // any sensor sample. Checkerboard halves must both prefer the candidate.
    float2 before = 0, after = 0;
    for (int y = 0; y < 4; ++y)
        for (int x = 0; x < 4; ++x) {
            int2 p = pixel + int2(2 * x + 1, 2 * y + 1);
            float4 a = ref.read(uint2(p));
            int fold = (x + y) % 2;
            before[fold] += dot(abs(a - src.read(uint2(p))), float4(0.25f));
            after[fold] += dot(abs(a - resampled(src, float2(p) + delta)), float4(0.25f));
        }
    if (any(after >= 0.97f * before)) return;
    out.write(float4(delta, 0, 0), gid);
}
kernel void detailResample(texture2d<float, access::read> src [[texture(0)]],
                           texture2d<float, access::read> shifts [[texture(1)]],
                           texture2d<float, access::write> out [[texture(2)]],
                           uint2 gid [[thread_position_in_grid]]) {
    uint2 tile = gid / 8;
    float2 d = all(tile < uint2(shifts.get_width(), shifts.get_height())) ? shifts.read(tile).xy : float2(0);
    out.write(any(d != 0) ? resampled(src, float2(gid) + d) : src.read(gid), gid);
}
