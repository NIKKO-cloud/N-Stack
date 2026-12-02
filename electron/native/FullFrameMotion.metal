#include <metal_stdlib>
using namespace metal;

// Layouts shared with Sensor and MotionWindowState in Swift.
struct MotionSensor { float4 black, span, shot, read, white; };
struct MotionWindowState { uint seen; float score; uint frame, phase; };

static float4 motionSamples(texture2d<uint, access::read> raw, uint2 p,
                            constant MotionSensor &sensor, uint phase) {
    float4 v(raw.read(p).r, raw.read(p + uint2(2, 0)).r,
             raw.read(p + uint2(0, 2)).r, raw.read(p + uint2(2, 2)).r);
    return (v - sensor.black[phase]) / sensor.span[phase];
}

// An 8x8 RAW window starts every 4 pixels. Each phase is tested separately so an
// isoluminant or red-only target can veto averaging. The last window follows the
// last actual photosite of its phase, including for odd sensor dimensions.
kernel void checkAverageMotion(texture2d<uint, access::read> anchor [[texture(0)]],
                               texture2d<uint, access::read> peer [[texture(1)]],
                               device MotionWindowState *windows [[buffer(0)]],
                               constant MotionSensor &a [[buffer(1)]],
                               constant MotionSensor &b [[buffer(2)]],
                               constant float3 &cameraX [[buffer(3)]],
                               constant float3 &cameraY [[buffer(4)]],
                               constant uint &frame [[buffer(5)]],
                               uint2 tile [[thread_position_in_grid]]) {
    uint2 size(anchor.get_width(), anchor.get_height());
    uint columns = (size.x - 8 + 3) / 4 + 1;
    uint index = tile.y * columns + tile.x;
    MotionWindowState state = windows[index];
    float2 center = float2(min(tile * 4 + 4, size - 4));
    float3 position(1.0f, 2.0f * center / float2(size) - 1.0f);
    float2 shift(dot(cameraX, position), dot(cameraY, position)); // in Bayer cells
    for (uint phase = 0; phase < 4; ++phase) {
        uint2 offset(phase % 2, phase / 2);
        uint2 cells = (size + 1 - offset) / 2;
        uint2 origin = 2 * min(2 * tile, cells - 4) + offset;
        float sum = 0.0f;
        for (uint y = 0; y < 2; ++y) {
            for (uint x = 0; x < 2; ++x) {
                uint2 p = origin + uint2(x, y) * 4;
                float4 ref = motionSamples(anchor, p, a, phase);
                float4 other = motionSamples(peer, p, b, phase);
                float4 mid = (ref + other) * 0.5f;
                float2 slope = 0.5f * float2(mid.y - mid.x + mid.w - mid.z,
                                             mid.z - mid.x + mid.w - mid.y);
                float4 delta = other - ref + dot(shift, slope);
                // Linear compensation is exact on a ramp. Allow curvature at a
                // high-contrast edge when the fitted camera displacement is nonzero.
                float span = max(max(mid.x, mid.y), max(mid.z, mid.w))
                           - min(min(mid.x, mid.y), min(mid.z, mid.w));
                float slack = 0.5f * (abs(shift.x) + abs(shift.y)) * span;
                float4 variance = a.shot[phase] * max(ref, 0.0f) + a.read[phase]
                                + b.shot[phase] * max(other, 0.0f) + b.read[phase];
                float floor = 0.25f / (a.span[phase] * a.span[phase])
                            + 0.25f / (b.span[phase] * b.span[phase]);
                float4 z = sign(delta) * max(abs(delta) - slack, 0.0f) * rsqrt(max(variance, floor));
                // One defective photosite can contribute at most one score unit.
                sum += dot(clamp(z, -4.0f, 4.0f), float4(1.0f));
            }
        }
        float score = abs(sum) / 4.0f; // square root of 16 distinct photosites
        if (score < 6.0f) continue;
        uint signBit = 1u << (phase + (sum < 0 ? 4u : 0u));
        bool repeated = (state.seen & signBit) != 0;
        if ((repeated || score >= 8.0f) && score > state.score) {
            state.score = score;
            state.frame = frame;
            state.phase = phase;
        }
        state.seen |= signBit;
    }
    windows[index] = state;
}
