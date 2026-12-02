#include <metal_stdlib>
using namespace metal;

struct Sensor {
    float4 black, span, shot, read, white;
};
struct Strip {
    int width, height, top, rows, count, anchor, step, mode;
    int2 pad;
    int writeTop, writeEnd, minimumSupport;
};
struct Decision {
    float4 background;
    float cut, side, contrast;
    int strong;
};

static float light(float4 v) { return dot(v, float4(0.25f)); }
static float magnitude(float4 v) { return sqrt(dot(v, v) * 0.25f); }
static bool valid(float4 v) { return v.x > -1.5f; }
static bool inFrame(int2 q, constant Strip &s) { return all(q >= 0) && q.x < s.width && q.y < s.height; }
static ushort4 rawCell(texture2d<uint, access::read> raw, int2 cell) {
    uint2 p = uint2(cell) * 2;
    return ushort4(raw.read(p).x, raw.read(p + uint2(1, 0)).x, raw.read(p + uint2(0, 1)).x, raw.read(p + 1).x);
}
static float4 readCell(texture2d<uint, access::read> raw, int2 cell, device const Sensor &m) {
    float4 v = float4(rawCell(raw, cell));
    return any(v >= m.white - 2) ? float4(-2) : (v - m.black) / m.span;
}
static float4 sigmaAt(float4 v, device const Sensor &m) {
    return sqrt(max(1.0f / (m.span * m.span), m.shot * max(v, 0.0f) + m.read));
}
static int2 ringOffset(int j, int r) {
    constexpr int2 ring[] = {int2(-2, -2), int2(-1, -2), int2(0, -2), int2(1, -2), int2(2, -2), int2(2, -1),
                             int2(2, 0),   int2(2, 1),   int2(2, 2),  int2(1, 2),  int2(0, 2),  int2(-1, 2),
                             int2(-2, 2),  int2(-2, 1),  int2(-2, 0), int2(-2, -1)};
    return ring[j] * r / 2;
}
kernel void backgroundGuide(texture2d<uint, access::read> raw [[texture(0)]],
                            texture2d<int, access::read> field [[texture(1)]], device float *guides [[buffer(0)]],
                            device const Sensor *meta [[buffer(1)]], constant Strip &s [[buffer(2)]],
                            constant int4 &index [[buffer(3)]], uint2 gid [[thread_position_in_grid]]) {
    int node = (int(gid.y) * index.z + int(gid.x)) * 16;
    int2 shift = index.x == s.anchor ? int2(0) : field.read(gid).xy;
    int2 center = (int2(gid) + 1) * s.step - s.pad / 2;
    for (int j = 0; j < 16; ++j) {
        int2 q = center + ringOffset(j, max(3, s.step / 2)) + shift;
        float4 v = inFrame(q, s) ? readCell(raw, q, meta[index.x]) : float4(-2);
        guides[index.y * index.z * index.w * 16 + node + j] = valid(v) ? light(v) : -2;
    }
}
kernel void backgroundRefine(texture2d<uint, access::read> raw [[texture(0)]],
                             texture2d<int, access::read> field [[texture(1)]],
                             device const float *guide [[buffer(0)]], device const Sensor *meta [[buffer(1)]],
                             constant Strip &s [[buffer(2)]], constant int4 &idx [[buffer(3)]],
                             texture2d<int, access::write> result [[texture(2)]], constant int *ids [[buffer(5)]],
                             uint2 gid [[thread_position_in_grid]]) {
    int node = int(gid.y) * idx.z + int(gid.x), size = idx.z * idx.w, f = idx.x;
    int2 coarse = f == s.anchor ? int2(0) : field.read(gid).xy;
    result.write(int4(coarse, 0, 0), gid);
    // A spatially consistent coarse field is already reliable. Restrict
    // guide-based corrections to tiles where the neighboring fields disagree.
    int same = 0;
    for (int y = -1; y <= 1; ++y)
        for (int x = -1; x <= 1; ++x) {
            int2 loc = clamp(int2(gid) + int2(x, y), int2(0), idx.zw - 1);
            if (all(field.read(uint2(loc)).xy == coarse))
                ++same;
        }
    if (same >= 7 || f == s.anchor)
        return;
    int2 center = (int2(gid) + 1) * s.step - s.pad / 2;
    float target[16], anchor[16];
    for (int j = 0; j < 16; ++j) {
        float vals[5];
        int n = 0;
        anchor[j] = -2;
        for (int g = 0; g < idx.y; ++g) {
            float v = guide[(g * size + node) * 16 + j];
            if (ids[g] == s.anchor)
                anchor[j] = v;
            if (ids[g] == f || v < -1.5f)
                continue;
            int k = n;
            while (k > 0 && vals[k - 1] > v) {
                vals[k] = vals[k - 1];
                --k;
            }
            vals[k] = v;
            ++n;
        }
        target[j] = n >= 2 ? 0.5f * (vals[(n - 1) / 2] + vals[n / 2]) : -2;
    }
    float best = 1e10f, base = 1e10f, baseAnchor = 1e10f;
    int2 picked = coarse;
    for (int k = -1; k < 9; ++k) {
        if (k == 4)
            continue;
        int2 delta = k < 0 ? int2(0) : int2(k % 3 - 1, k / 3 - 1);
        float cost = 0, anchorCost = 0;
        int count = 0;
        for (int j = 0; j < 16; ++j) {
            if (target[j] < -1.5f || anchor[j] < -1.5f)
                continue;
            int2 q = center + ringOffset(j, max(3, s.step / 2)) + coarse + delta;
            if (!inFrame(q, s))
                continue;
            float4 v = readCell(raw, q, meta[f]);
            if (!valid(v))
                continue;
            float sd = max(0.00001f, light(sigmaAt(target[j], meta[f])));
            cost += min(8.0f, abs(light(v) - target[j]) / sd);
            anchorCost += min(8.0f, abs(light(v) - anchor[j]) / sd);
            ++count;
        }
        if (count < 10)
            continue;
        cost /= count;
        anchorCost /= count;
        if (k < 0) {
            base = best = cost;
            baseAnchor = anchorCost;
        } else if (base < 1e9f && cost < best && cost + 0.10f < 0.94f * base &&
                   anchorCost <= 1.05f * baseAnchor + 0.10f) {
            picked = coarse + delta;
            best = cost;
        }
    }
    result.write(int4(picked, 0, 0), gid);
}
kernel void backgroundRingField(texture2d<int, access::read> field [[texture(0)]],
                                texture2d<int, access::write> output [[texture(1)]],
                                uint2 gid [[thread_position_in_grid]]) {
    int2 best = field.read(gid).xy;
    // The object can bias its own tile. Accept a surrounding displacement
    // only when an absolute majority of the neighboring tiles agrees.
    int2 neighbors[9];
    for (int k = 0; k < 9; ++k)
        neighbors[k] = field
                           .read(uint2(clamp(int2(gid) + int2(k % 3 - 1, k / 3 - 1), int2(0),
                                             int2(field.get_width(), field.get_height()) - 1)))
                           .xy;
    for (int k = 0; k < 9; ++k) {
        int votes = 0;
        for (int j = 0; j < 9; ++j)
            votes += all(neighbors[k] == neighbors[j]);
        if (votes >= 5) {
            best = neighbors[k];
            break;
        }
    }
    output.write(int4(best, 0, 0), gid);
}
kernel void backgroundPack(texture2d<uint, access::read> raw [[texture(0)]],
                           texture2d<float, access::read> hot [[texture(1)]],
                           texture2d<int, access::read> field [[texture(2)]],
                           device const Sensor *meta [[buffer(1)]], constant Strip &s [[buffer(2)]],
                           constant int4 &idx [[buffer(3)]], device ushort4 *data [[buffer(4)]],
                           uint2 gid [[thread_position_in_grid]]) {
    int2 p = int2(gid) + int2(0, s.top), q = p;
    if (idx.x != s.anchor) {
        float2 grid = (float2(p) + 0.5f + float2(s.pad) * 0.5f) / float(s.step) - 1;
        int2 node = clamp(int2(round(grid)), int2(0), idx.zw - 1);
        q += field.read(uint2(node)).xy;
    }
    ushort4 v = ushort4(65535);
    if (inFrame(q, s) && all(meta[idx.x].shot + meta[idx.x].read > 0)) {
        ushort4 observed = rawCell(raw, q);
        uint2 xy = uint2(q) * 2;
        if (all(float4(observed) < meta[idx.x].white - 2) &&
            max(max(hot.read(xy).x, hot.read(xy + uint2(1, 0)).x),
                max(hot.read(xy + uint2(0, 1)).x, hot.read(xy + 1).x)) <= 0.1f)
            v = observed;
    }
    data[(idx.x * s.rows + int(gid.y)) * s.width + gid.x] = v;
}
static float4 sampleAt(device const ushort4 *data, device const Sensor *meta, int f, int2 p, constant Strip &s) {
    ushort4 v = data[(f * s.rows + p.y) * s.width + p.x];
    return v.x == 65535 ? float4(-2) : (float4(v) - meta[f].black) / meta[f].span;
}
static bool inside(int2 p, constant Strip &s) { return all(p >= 0) && p.x < s.width && p.y < s.rows; }

static void addMotionIntensity(float signal, float variance, thread float &mean, thread float &weight,
                               thread float &squared) {
    float w = 1.0f / variance, delta = signal - mean;
    weight += w;
    mean += w * delta / weight;
    squared += w * delta * (signal - mean);
}

// Reduced chi-square of the registered burst tests whether sensor noise alone explains the
// variation. Separately retain each frame's disagreement with the chosen reference state.
kernel void motionScores(device const ushort4 *data [[buffer(0)]], device const Sensor *meta [[buffer(1)]],
                         constant Strip &s [[buffer(2)]], device half *distance [[buffer(3)]],
                         device half *activity [[buffer(4)]], uint2 gid [[thread_position_in_grid]]) {
    int2 p = int2(gid);
    int address = p.y * s.width + p.x, plane = s.rows * s.width;
    float4 anchor = sampleAt(data, meta, s.anchor, p, s);
    float4 anchorSigma = sigmaAt(anchor, meta[s.anchor]);
    float4 mean = 0, weights = 0, squared = 0;
    float lumaMean = 0, lumaWeight = 0, lumaSquared = 0;
    float edgeMean = 0, edgeWeight = 0, edgeSquared = 0;
    int count = 0, edgeCount = 0;
    int2 direction = int2(0);
    float4 left = 0, right = 0;
    float edgeAnchor = 0, edgeAnchorVar = 0;
    if (valid(anchor) && inside(p - 1, s) && inside(p + 1, s)) {
        int2 dx(1, 0), dy(0, 1);
        float4 l = sampleAt(data, meta, s.anchor, p - dx, s), r = sampleAt(data, meta, s.anchor, p + dx, s);
        float4 u = sampleAt(data, meta, s.anchor, p - dy, s), b = sampleAt(data, meta, s.anchor, p + dy, s);
        float2 gradient(light(r - l), light(b - u));
        if (valid(l) && valid(r) && valid(u) && valid(b) &&
            dot(gradient, gradient) > 6.0f * light(anchorSigma * anchorSigma)) {
            // Quantize the edge tangent to the nearest axial or diagonal direction. Pool only
            // detection evidence along that contour; the output still samples its own CFA cell.
            float2 t(-gradient.y, gradient.x);
            direction = abs(t.x) > 2.414f * abs(t.y)   ? dx
                        : abs(t.y) > 2.414f * abs(t.x) ? dy
                                                       : int2(1, t.x * t.y > 0 ? 1 : -1);
            left = sampleAt(data, meta, s.anchor, p - direction, s);
            right = sampleAt(data, meta, s.anchor, p + direction, s);
            if (valid(left) && valid(right)) {
                float4 sl = sigmaAt(left, meta[s.anchor]), sr = sigmaAt(right, meta[s.anchor]);
                edgeAnchor = light(anchor + left + right) / 3;
                edgeAnchorVar = light(anchorSigma * anchorSigma + sl * sl + sr * sr) / 36;
            } else
                direction = int2(0);
        }
    }
    for (int f = 0; f < s.count; ++f) {
        float4 v = sampleAt(data, meta, f, p, s);
        float energy = 1.0f;
        if (valid(anchor) && valid(v)) {
            float4 sd = sigmaAt(anchor, meta[f]);
            float4 variance = sd * sd;
            float4 w = 1 / variance, delta = v - mean;
            weights += w;
            mean += (w / weights) * delta;
            squared += w * delta * (v - mean);
            float4 diff = v - anchor;
            float4 pairVariance = variance + anchorSigma * anchorSigma;
            float channelEnergy = light(min(64.0f, diff * diff / pairVariance));
            // A faint contour often moves the four raw samples in the same direction.
            // Propagate their sensor variances through the mean before testing this component.
            addMotionIntensity(light(v), light(variance) * 0.25f, lumaMean, lumaWeight, lumaSquared);
            float lumaDistance = 4.0f * light(diff) * light(diff) / light(pairVariance);
            energy = max(channelEnergy, 0.72f * min(64.0f, lumaDistance));
            if (any(direction != 0)) {
                float4 a = sampleAt(data, meta, f, p - direction, s), b = sampleAt(data, meta, f, p + direction, s);
                if (valid(a) && valid(b)) {
                    float4 sa = sigmaAt(left, meta[f]), sb = sigmaAt(right, meta[f]);
                    float edgeVar = light(variance + sa * sa + sb * sb) / 36;
                    float intensity = light(a + b + v) / 3;
                    addMotionIntensity(intensity, edgeVar, edgeMean, edgeWeight, edgeSquared);
                    float delta = intensity - edgeAnchor;
                    energy = max(energy, 0.65f * min(64.0f, delta * delta / (edgeVar + edgeAnchorVar)));
                    ++edgeCount;
                }
            }
            ++count;
        }
        distance[f * plane + address] = half(energy);
    }
    float dof = float(max(1, count - 1));
    float dispersion = max(light(clamp(squared / dof, 0.0f, 64.0f)), 0.75f * clamp(lumaSquared / dof, 0.0f, 64.0f));
    if (edgeCount >= 2)
        dispersion = max(dispersion, 0.70f * clamp(edgeSquared / (edgeCount - 1), 0.0f, 64.0f));
    activity[address] = half(count > 1 ? dispersion : 0);
}

static float motionNeighborhood(device const half *map, int2 p, constant Strip &s) {
    float surrounding = 0;
    int count = 0;
    for (int y = -1; y <= 1; ++y)
        for (int x = -1; x <= 1; ++x) {
            int2 q = p + int2(x, y);
            if ((x || y) && inside(q, s)) {
                surrounding += min(32.0f, float(map[q.y * s.width + q.x]));
                ++count;
            }
        }
    return 0.42f * float(map[p.y * s.width + p.x]) + 0.58f * surrounding / max(1, count);
}

// The existing high-strength Fourier result is already in output. Only write pixels
// with spatially supported temporal variation. At an occlusion the reference stays eligible.
kernel void motionMerge(device const ushort4 *data [[buffer(0)]], device const Sensor *meta [[buffer(1)]],
                        constant Strip &s [[buffer(2)]], device const half *distance [[buffer(3)]],
                        device const half *activity [[buffer(4)]],
                        texture2d<float, access::read_write> output [[texture(0)]],
                        uint2 gid [[thread_position_in_grid]]) {
    int2 p = int2(gid) + int2(0, s.writeTop - s.top);
    float4 anchor = sampleAt(data, meta, s.anchor, p, s);
    if (!valid(anchor))
        return;
    float uncertainty = rsqrt(float(max(1, s.count - 1)));
    float blend = smoothstep(1.50f + uncertainty, 3.25f + uncertainty, motionNeighborhood(activity, p, s));
    if (blend <= 0)
        return;
    int plane = s.rows * s.width;
    float4 sum = 0, weights = 0;
    for (int f = 0; f < s.count; ++f) {
        float4 v = sampleAt(data, meta, f, p, s);
        if (!valid(v))
            continue;
        float confidence = 1;
        if (f != s.anchor) {
            float score = motionNeighborhood(distance + f * plane, p, s);
            confidence = 1.0f - smoothstep(1.65f, 4.25f, score);
        }
        float4 sd = sigmaAt(anchor, meta[f]);
        float4 w = confidence * confidence / (sd * sd);
        sum += w * v;
        weights += w;
    }
    uint2 xy = 2 * (gid + uint2(0, s.writeTop));
    float4 hq(output.read(xy).x, output.read(xy + uint2(1, 0)).x, output.read(xy + uint2(0, 1)).x,
              output.read(xy + 1).x);
    float4 raw = (sum / weights) * meta[s.anchor].span + meta[s.anchor].black;
    raw = mix(hq, raw, blend);
    output.write(raw.x, xy);
    output.write(raw.y, xy + uint2(1, 0));
    output.write(raw.z, xy + uint2(0, 1));
    output.write(raw.w, xy + 1);
}

static bool supporter(float4 v, float cut, float side) { return (side > 0 ? light(v) > cut : light(v) <= cut); }

kernel void backgroundClassify(device const ushort4 *data [[buffer(0)]], device const Sensor *meta [[buffer(1)]],
                               constant Strip &s [[buffer(2)]], device Decision *decisions [[buffer(3)]],
                               uint2 gid [[thread_position_in_grid]]) {
    int2 p = int2(gid);
    int address = p.y * s.width + p.x;
    Decision d = {float4(0), 0, 0, 0, 0};
    decisions[address] = d;
    float low = 2, high = -2, sorted[16];
    int n = 0;
    // A cheap range test leaves the full decision rule for possible foreground only.
    for (int f = 0; f < s.count; ++f) {
        float4 v = sampleAt(data, meta, f, p, s);
        if (!valid(v))
            continue;
        float l = light(v);
        low = min(low, l);
        high = max(high, l);
        ++n;
    }
    if (n < 4 || high - low < 3.2f * light(sigmaAt((low + high) * 0.5f, meta[s.anchor])))
        return;
    float cut = (low + high) * 0.5f;
    if (n <= 16) {
        int used = 0;
        for (int f = 0; f < s.count; ++f) {
            float4 v = sampleAt(data, meta, f, p, s);
            if (!valid(v))
                continue;
            float l = light(v);
            int j = used;
            while (j > 0 && sorted[j - 1] > l) {
                sorted[j] = sorted[j - 1];
                --j;
            }
            sorted[j] = l;
            ++used;
        }
        float gap = 0;
        for (int j = 1; j < n; ++j)
            if (sorted[j] - sorted[j - 1] > gap) {
                gap = sorted[j] - sorted[j - 1];
                cut = (sorted[j] + sorted[j - 1]) * 0.5f;
            }
        if (gap < 1.6f * light(sigmaAt(cut, meta[s.anchor])))
            return;
    } else {
        for (int j = 0; j < 4; ++j) {
            float2 sum = 0;
            int2 count = 0;
            for (int f = 0; f < s.count; ++f) {
                float4 v = sampleAt(data, meta, f, p, s);
                if (valid(v)) {
                    int g = light(v) > cut;
                    sum[g] += light(v);
                    ++count[g];
                }
            }
            if (any(count == 0))
                return;
            cut = 0.5f * (sum.x / count.x + sum.y / count.y);
        }
    }
    float4 a = 0, b = 0;
    int na = 0, nb = 0;
    for (int f = 0; f < s.count; ++f) {
        float4 v = sampleAt(data, meta, f, p, s);
        if (!valid(v))
            continue;
        if (light(v) <= cut) {
            a += v;
            ++na;
        } else {
            b += v;
            ++nb;
        }
    }
    int required = max(s.minimumSupport, n / 2 + 1);
    if (max(na, nb) < required || min(na, nb) == 0)
        return;
    d.side = na > nb ? -1 : 1;
    d.cut = cut;
    float4 background = na > nb ? a / na : b / nb, other = na > nb ? b / nb : a / na;
    float4 scale = sigmaAt(background, meta[s.anchor]), sum = 0;
    int support = 0, bins = 0;
    for (int f = 0; f < s.count; ++f) {
        float4 v = sampleAt(data, meta, f, p, s);
        if (valid(v) && supporter(v, cut, d.side) &&
            magnitude((v - background) / max(scale, sigmaAt(background, meta[f]))) < 2.8f) {
            sum += v;
            ++support;
            bins |= 1 << min(2, 3 * f / s.count);
        }
    }
    if (support < required || popcount(uint(bins)) < 2)
        return;
    d.background = sum / support;
    // Measure the gradient in the candidate background, not in the possibly
    // obscured reference. A fraction of a CFA cell of registration error at
    // a fine edge can be much larger than the sensor's shot/read noise.
    float4 gradient2 = 0;
    for (int axis = 0; axis < 2; ++axis) {
        int2 off = axis == 0 ? int2(1, 0) : int2(0, 1), left = p - off, right = p + off;
        if (!inside(left, s) || !inside(right, s))
            continue;
        float4 grad = 0;
        int used = 0;
        for (int f = 0; f < s.count; ++f) {
            float4 center = sampleAt(data, meta, f, p, s), l = sampleAt(data, meta, f, left, s),
                   r = sampleAt(data, meta, f, right, s);
            if (valid(center) && valid(l) && valid(r) && supporter(center, cut, d.side)) {
                grad += (r - l) * 0.5f;
                ++used;
            }
        }
        if (used > 0) {
            grad /= used;
            gradient2 += grad * grad;
        }
    }
    float4 diff = (d.background - other) / sqrt(scale * scale + 0.20f * gradient2);
    if (max(dot(float4(diff > 2.5f), float4(1)), dot(float4(diff < -2.5f), float4(1))) < 2)
        return;
    d.contrast = magnitude(diff);
    if (d.contrast < 3.8f)
        return;
    float4 rawContrast = abs((d.background - other) / scale);
    d.strong = dot(float4(rawContrast > 6.0f), float4(1)) >= 3 && magnitude(rawContrast) > 8 ? 2 : 1;
    decisions[address] = d;
}

// Validate the temporal labels against pairs of samples on opposite sides of the
// component. Both states must agree in the surrounding scene. A majority object
// whose outline fits the exterior worse than its alternative is not inserted.
static float contextScore(device const ushort4 *data, device const Sensor *meta, constant Strip &s, int2 p,
                          int2 seed, Decision d, float4 bg, float4 fg, float4 sigma) {
    constexpr int2 dirs[] = {int2(1, 0), int2(-1, 0),  int2(0, 1),  int2(0, -1),
                             int2(1, 1), int2(-1, -1), int2(1, -1), int2(-1, 1)};
    float evidence = 0;
    int stable = 0, crossings = 0;
    float sign = d.side;
    float minDifference = max(1.7f, abs(light((bg - fg) / sigma)) * 0.28f);
    for (int j = 0; j < 8; ++j) {
        float4 previousB = bg, previousF = fg;
        float costB = 0, costF = 0;
        for (int r = 1; r <= 8; ++r) {
            int2 q = p + dirs[j] * r;
            if (!inside(q, s))
                break;
            float4 a = 0, b = 0;
            int na = 0, nb = 0;
            for (int f = 0; f < s.count; ++f) {
                float4 mark = sampleAt(data, meta, f, seed, s), v = sampleAt(data, meta, f, q, s);
                if (!valid(mark) || !valid(v))
                    continue;
                if (supporter(mark, d.cut, d.side)) {
                    a += v;
                    ++na;
                } else {
                    b += v;
                    ++nb;
                }
            }
            if (na < 2 || nb == 0)
                break;
            a /= na;
            b /= nb;
            // Compare the spatial variation of BOTH states all the way to
            // an observed common exterior. Pairing opposite directions also
            // tolerates ordinary brightness gradients through the object.
            costB += max(0.0f, magnitude((a - previousB) / sigma) - 0.85f);
            costF += max(0.0f, magnitude((b - previousF) / sigma) - 0.85f);
            float separation = light((a - b) / sigma) * sign;
            if (separation < -minDifference) {
                ++crossings;
                break;
            }
            if (magnitude((a - b) / sigma) < minDifference) {
                evidence += clamp(costF - costB, -8.0f, 8.0f);
                stable |= 1 << j;
                break;
            }
            previousB = a;
            previousF = b;
        }
    }
    int rays = popcount(uint(stable));
    int oppositePairs = popcount(uint(stable & (stable >> 1) & 0x55));
    if (rays < 5 || oppositePairs < 2 || crossings > 1)
        return 0;
    // A matched local contrast test across all four CFA phases. Fit the common
    // exterior independently on opposite sides so a lighting gradient cancels.
    // Pooling signed contrast avoids interpreting a textured patch's total
    // variation alone as an object boundary.
    float4 interiorB = 0, interiorF = 0, exterior = 0;
    float wi = 0, we = 0;
    for (int y = -6; y <= 6; y += 2)
        for (int x = -6; x <= 6; x += 2) {
            int2 q = p + int2(x, y);
            if (!inside(q, s))
                continue;
            float4 a = 0, b = 0;
            int na = 0, nb = 0;
            for (int f = 0; f < s.count; ++f) {
                float4 mark = sampleAt(data, meta, f, seed, s), v = sampleAt(data, meta, f, q, s);
                if (!valid(mark) || !valid(v))
                    continue;
                if (supporter(mark, d.cut, d.side)) {
                    a += v;
                    ++na;
                } else {
                    b += v;
                    ++nb;
                }
            }
            if (na < 2 || nb == 0)
                continue;
            a /= na;
            b /= nb;
            float delta = light((a - b) / sigma) * sign;
            if (delta > minDifference) {
                float w = min(1.0f, delta / max(2.0f, d.contrast));
                interiorB += w * a;
                interiorF += w * b;
                wi += w;
            } else if (abs(delta) < 2.0f) {
                float w = 1.0f / (1 + 0.035f * (x * x + y * y));
                exterior += w * 0.5f * (a + b);
                we += w;
            }
        }
    float score = evidence / rays;
    if (wi >= 2 && we >= 5) {
        float4 outside = exterior / we;
        float bgResponse = magnitude((interiorB / wi - outside) / sigma);
        float fgResponse = magnitude((interiorF / wi - outside) / sigma);
        score = 0.5f * score + 0.5f * clamp(fgResponse - bgResponse, -8.0f, 8.0f);
    }
    return score;
}
// Score complete local transitions in a separate pass. Neighboring observations
// can then vote on which state joins the exterior across the entire small mask.
kernel void backgroundContext(device const ushort4 *data [[buffer(0)]], device const Sensor *meta [[buffer(1)]],
                              constant Strip &s [[buffer(2)]], device const Decision *decisions [[buffer(3)]],
                              device float *votes [[buffer(4)]], uint2 gid [[thread_position_in_grid]]) {
    int2 p = int2(gid);
    int pos = p.y * s.width + p.x;
    Decision d = decisions[pos];
    votes[pos] = 0;
    if (!d.strong)
        return;
    float4 fg = 0;
    int count = 0;
    for (int f = 0; f < s.count; ++f) {
        float4 v = sampleAt(data, meta, f, p, s);
        if (valid(v) && !supporter(v, d.cut, d.side)) {
            fg += v;
            ++count;
        }
    }
    if (count > 0)
        votes[pos] =
            contextScore(data, meta, s, p, p, d, d.background, fg / count, sigmaAt(d.background, meta[s.anchor]));
}
static bool sameLabels(device const ushort4 *data, device const Sensor *meta, constant Strip &s, int2 p, Decision a,
                       int2 q, Decision b) {
    if (!b.strong || a.side != b.side)
        return false;
    int mismatch = 0, common = 0;
    for (int f = 0; f < s.count; ++f) {
        float4 u = sampleAt(data, meta, f, p, s), v = sampleAt(data, meta, f, q, s);
        if (!valid(u) || !valid(v))
            continue;
        bool outA = !supporter(u, a.cut, a.side), outB = !supporter(v, b.cut, b.side);
        mismatch += outA != outB;
        common += outA && outB;
        if (mismatch > 1)
            return false;
    }
    return common > 0;
}
kernel void backgroundRestore(device const ushort4 *data [[buffer(0)]], device const Sensor *meta [[buffer(1)]],
                              constant Strip &s [[buffer(2)]], device const Decision *decisions [[buffer(3)]],
                              device const float *votes [[buffer(4)]],
                              device const uint4 *eyes [[buffer(5)]], constant uint &eyeCount [[buffer(6)]],
                              texture2d<float, access::read_write> output [[texture(0)]],
                              uint2 gid [[thread_position_in_grid]]) {
    int2 p = int2(gid) + int2(0, s.writeTop - s.top);
    uint2 cell = gid + uint2(0, s.writeTop);
    for (uint i = 0; i < eyeCount; ++i) {
        uint4 box = eyes[i];
        if (any(cell < box.xy) || any(cell >= box.zw)) continue;
        float4 anchor = sampleAt(data, meta, s.anchor, p, s);
        if (!valid(anchor)) return;
        float4 sum = 0, weights = 0, anchorSigma = sigmaAt(anchor, meta[s.anchor]);
        int different = 0;
        for (int f = 0; f < s.count; ++f) {
            float4 v = sampleAt(data, meta, f, p, s);
            if (!valid(v)) continue;
            float4 sd = sigmaAt(anchor, meta[f]);
            float error = magnitude((v - anchor) / sqrt(sd * sd + anchorSigma * anchorSigma));
            if (error <= 2.5f) {
                float4 w = 1.0f / (sd * sd);
                sum += v * w;
                weights += w;
            } else if (error >= 4.0f) {
                ++different;
            }
        }
        if (different >= 2 && all(weights > 0)) {
            float4 raw = (sum / weights) * meta[s.anchor].span + meta[s.anchor].black;
            uint2 xy = 2 * cell;
            output.write(raw.x, xy);
            output.write(raw.y, xy + uint2(1, 0));
            output.write(raw.z, xy + uint2(0, 1));
            output.write(raw.w, xy + 1);
        }
        return;
    }
    int2 seed = p;
    Decision d = decisions[p.y * s.width + p.x];
    if (!d.strong && s.mode == 0)
        return;
    if (s.mode != 0) {
        float best = 0;
        Decision chosen = d;
        bool found = false;
        for (int y = -2; y <= 2; ++y)
            for (int x = -2; x <= 2; ++x) {
                int2 q = p + int2(x, y);
                if (!inside(q, s))
                    continue;
                Decision next = decisions[q.y * s.width + q.x];
                float score = next.contrast / (1 + abs(x) + abs(y));
                if (!next.strong || score <= best)
                    continue;
                int matches = 0, columns = 0, lines = 0;
                for (int j = -1; j <= 1; ++j)
                    for (int i = -1; i <= 1; ++i) {
                        int2 r = q + int2(i, j);
                        if (!inside(r, s))
                            continue;
                        Decision neighbor = decisions[r.y * s.width + r.x];
                        bool agrees = sameLabels(data, meta, s, q, next, r, neighbor);
                        if (agrees) {
                            ++matches;
                            columns |= 1 << (i + 1);
                            lines |= 1 << (j + 1);
                        }
                    }
                if (matches >= 4 && popcount(uint(columns)) >= 2 && popcount(uint(lines)) >= 2) {
                    found = true;
                    best = score;
                    chosen = next;
                    seed = q;
                }
            }
        if (!found && d.strong == 2 && votes[p.y * s.width + p.x] > 0.2f) {
            // A single CFA-sized transient on a smooth, stable exterior.
            int quiet = 0;
            for (int y = -1; y <= 1; ++y)
                for (int x = -1; x <= 1; ++x) {
                    int2 q = p + int2(x, y);
                    if (!inside(q, s) || (x == 0 && y == 0))
                        continue;
                    float lo = 2, hi = -2;
                    int n = 0;
                    for (int f = 0; f < s.count; ++f) {
                        float4 v = sampleAt(data, meta, f, q, s);
                        if (valid(v)) {
                            lo = min(lo, light(v));
                            hi = max(hi, light(v));
                            ++n;
                        }
                    }
                    quiet += n == s.count && hi - lo < 4.0f * light(sigmaAt(d.background, meta[s.anchor]));
                }
            found = quiet >= 6;
        }
        if (!found)
            return;
        // When the cell has its own well-separated states, keep its own frame
        // membership. A neighboring cell can be covered in a different frame.
        if (d.strong && sameLabels(data, meta, s, p, d, seed, chosen))
            seed = p;
        else
            d = chosen;
    }
    float4 bg = 0, fg = 0;
    int nb = 0, nf = 0, observed = 0;
    for (int f = 0; f < s.count; ++f) {
        float4 mark = sampleAt(data, meta, f, seed, s), v = sampleAt(data, meta, f, p, s);
        if (valid(v))
            ++observed;
        if (!valid(mark) || !valid(v))
            continue;
        if (supporter(mark, d.cut, d.side)) {
            bg += v;
            ++nb;
        } else {
            fg += v;
            ++nf;
        }
    }
    if (nb < max(s.minimumSupport, observed / 2 + 1) || nf == 0)
        return;
    bg /= nb;
    fg /= nf;
    float4 sd = sigmaAt(bg, meta[s.anchor]);
    // Revalidate the borrowed labels locally; never borrow the neighbor's RAW values.
    float4 sum = 0;
    int count = 0, bins = 0;
    for (int f = 0; f < s.count; ++f) {
        float4 mark = sampleAt(data, meta, f, seed, s), v = sampleAt(data, meta, f, p, s);
        if (valid(mark) && valid(v) && supporter(mark, d.cut, d.side) &&
            magnitude((v - bg) / max(sd, sigmaAt(bg, meta[f]))) < 2.8f) {
            sum += v;
            ++count;
            bins |= 1 << min(2, 3 * f / s.count);
        }
    }
    if (count < max(s.minimumSupport, observed / 2 + 1) || popcount(uint(bins)) < 2)
        return;
    bg = sum / count;
    if (light((bg - fg) / sd) * d.side < (all(p == seed) ? 2.2f : 1.65f))
        return;
    float score = votes[seed.y * s.width + seed.x];
    if (s.mode != 0) {
        float total = 0;
        int n = 0;
        for (int y = -4; y <= 4; ++y)
            for (int x = -4; x <= 4; ++x) {
                if (x * x + y * y > 16)
                    continue;
                int2 q = seed + int2(x, y);
                if (!inside(q, s))
                    continue;
                int index = q.y * s.width + q.x;
                if (votes[index] == 0 || !sameLabels(data, meta, s, seed, d, q, decisions[index]))
                    continue;
                total += clamp(votes[index], -4.0f, 4.0f);
                ++n;
            }
        if (n > 0)
            score = total / n;
    }
    if (s.mode != 0 && score <= 0.45f && nf <= max(2, s.count / 4) && d.strong == 2) {
        // A crossing object appears at nearby positions in different captures.
        // Require a coherent displaced footprint with disjoint minority times,
        // a strong signal and a locally observed majority background.
        int trackVotes = 0;
        for (int y = -6; y <= 6 && trackVotes < 3; y += 2)
            for (int x = -6; x <= 6 && trackVotes < 3; x += 2) {
                int radius = x * x + y * y;
                if (radius < 9 || radius > 36)
                    continue;
                int2 q = seed + int2(x, y);
                if (!inside(q, s))
                    continue;
                Decision n = decisions[q.y * s.width + q.x];
                if (n.strong != 2 || n.side != d.side)
                    continue;
                int shared = 0, otherCount = 0, distance = s.count;
                int lastA = -s.count, lastB = -s.count;
                for (int f = 0; f < s.count; ++f) {
                    float4 u = sampleAt(data, meta, f, seed, s), v = sampleAt(data, meta, f, q, s);
                    if (!valid(u) || !valid(v))
                        continue;
                    bool a = !supporter(u, d.cut, d.side), b = !supporter(v, n.cut, n.side);
                    shared += a && b;
                    otherCount += b;
                    if (a) {
                        lastA = f;
                        distance = min(distance, f - lastB);
                    }
                    if (b) {
                        lastB = f;
                        distance = min(distance, f - lastA);
                    }
                }
                if (!shared && otherCount > 0 && otherCount <= 2 && distance <= 2)
                    ++trackVotes;
            }
        if (trackVotes >= 3 && score > -2.0f)
            score = 1.0f;
    }
    if (score <= 0.45f)
        return;
    uint2 xy = uint2(p.x, p.y + s.top) * 2;
    // Reject a replacement that is already clean or whose change cannot be
    // explained by a mixture of the two observed RAW states.
    float4 original(output.read(xy).x, output.read(xy + uint2(1, 0)).x,
                    output.read(xy + uint2(0, 1)).x, output.read(xy + 1).x);
    original = (original - meta[s.anchor].black) / meta[s.anchor].span;
    float4 direction = (fg - bg) / sd;
    float4 offset = (original - bg) / sd;
    float fraction = dot(offset, direction) / max(1.0f, dot(direction, direction));
    if (fraction < 0.10f || fraction > 1.45f ||
        magnitude(offset - fraction * direction) > 2.2f + 0.12f * magnitude(direction))
        return;
    float4 raw = bg * meta[s.anchor].span + meta[s.anchor].black;
    output.write(raw.x, xy);
    output.write(raw.y, xy + uint2(1, 0));
    output.write(raw.z, xy + uint2(0, 1));
    output.write(raw.w, xy + 1);
}
