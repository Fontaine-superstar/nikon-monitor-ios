#include <metal_stdlib>
using namespace metal;

// Port of MonitorEffects.java (AGSL RuntimeShader) to Metal.
// The 3D LUT lookup and luma scopes are evaluated in non-linear sRGB [0..1], regardless of the
// drawable's working color space. The atlas is a slice-padded 2D texture (1-texel clamped border per
// blue slice) so hardware bilinear filtering cannot bleed across adjacent blue slices.

struct Uniforms {
    float size;          // LUT edge length (N)
    float stride;        // padded slice stride = N + 2
    float columns;       // slices per atlas row = ceil(sqrt(N))
    float lutStrength;   // 0..1
    float splitMode;     // 0 = off, >0 = LUT right of split, <0 = LUT left of split (mirrored)
    float splitPos;      // 0..1 within the frame
    float frameWidth;    // pixels
    float zebra;         // 0 = off, else luma threshold 0..1
    float zebraDirection;// 0 = rising (x+y), 1 = falling (x-y)
    float peaking;       // 0/1
    float peakingStrength; // 0..1 sensitivity
    float falseColor;    // 0/1
    float3 peakingColor; // mark RGB
    float3 domainMin;
    float3 domainMax;
};

static inline float lumaSrgb(float3 c) { return dot(c, float3(0.2126, 0.7152, 0.0722)); }

static inline float2 locate(float2 rg, float slice, float columns, float stride) {
    float row = floor(slice / columns);
    // +1.5 lands on the centre of the first real texel inside the 1-texel guard border.
    return rg + float2(slice - row * columns, row) * stride + 1.5;
}

// The frame texture is sampled in normalized coordinates; the atlas in texel coordinates.
constexpr sampler frameSampler(address::clamp_to_edge, filter::linear);
constexpr sampler atlasSampler(address::clamp_to_edge, filter::linear);

// p is in *frame texel* space [0..frameWidth]x[0..frameHeight].
static inline float3 sampleFrame(texture2d<float, access::sample> frame, float2 p, float2 frameSize) {
    return clamp(frame.sample(frameSampler, p / frameSize).rgb, 0.0, 1.0);
}

kernel void monitorEffectsKernel(texture2d<float, access::sample> frame [[texture(0)]],
                                 texture2d<float, access::sample> atlas [[texture(1)]],
                                 constant Uniforms &u [[buffer(0)]],
                                 texture2d<float, access::write> out [[texture(2)]],
                                 uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= out.get_width() || gid.y >= out.get_height()) return;
    float2 outSize = float2(out.get_width(), out.get_height());
    float2 frameSize = float2(frame.get_width(), frame.get_height());
    // Aspect-fit the frame into the drawable and letterbox the rest (matches
    // FrameOverlay.fittedRect so grid / AF brackets stay aligned).
    float scale = min(outSize.x / frameSize.x, outSize.y / frameSize.y);
    float2 fitted = frameSize * scale;
    float2 origin = (outSize - fitted) * 0.5;
    float2 q = float2(gid) - origin;
    if (q.x < 0.0 || q.y < 0.0 || q.x >= fitted.x || q.y >= fitted.y) {
        out.write(float4(0.0, 0.0, 0.0, 1.0), gid);
        return;
    }
    // Frame texel coordinates [0..frameWidth] x [0..frameHeight].
    float2 p = q / scale;

    float3 srgb = sampleFrame(frame, p, frameSize);

    bool applyLut = u.lutStrength > 0.0 && (u.splitMode == 0.0
        || (u.splitMode > 0.0 ? p.x >= u.frameWidth * u.splitPos
                              : p.x <= u.frameWidth * (1.0 - u.splitPos)));
    if (!applyLut && u.falseColor < 0.5 && u.peaking < 0.5 && u.zebra <= 0.0) {
        out.write(float4(srgb, 1.0), gid);
        return;
    }

    float3 outSrgb = srgb;
    if (applyLut) {
        float3 v = clamp((srgb - u.domainMin) / (u.domainMax - u.domainMin), 0.0, 1.0) * (u.size - 1.0);
        float b = floor(v.b);
        // Bilinear within each blue slice (GPU), linear across slices (manual).
        float3 lower = atlas.sample(atlasSampler, locate(v.rg, b, u.columns, u.stride) / float2(atlas.get_width(), atlas.get_height())).rgb;
        float3 upper = atlas.sample(atlasSampler, locate(v.rg, min(b + 1.0, u.size - 1.0), u.columns, u.stride) / float2(atlas.get_width(), atlas.get_height())).rgb;
        outSrgb = mix(srgb, mix(lower, upper, v.b - b), u.lutStrength);
    }

    float level = lumaSrgb(srgb);
    if (u.falseColor > 0.5) {
        if (level < 0.10) outSrgb = float3(0.46, 0.17, 0.78);
        else if (level < 0.40) outSrgb = float3(0.16, 0.49, 0.86);
        else if (level < 0.55) outSrgb = float3(0.19, 0.76, 0.44);
        else if (level < 0.75) outSrgb = float3(level);
        else if (level < 0.95) outSrgb = float3(1.0, 0.77, 0.11);
        else outSrgb = float3(0.98, 0.23, 0.23);
    }
    if (u.peaking > 0.5) {
        float dx = lumaSrgb(sampleFrame(frame, p + float2(1.5, 0.0), frameSize))
                 - lumaSrgb(sampleFrame(frame, p - float2(1.5, 0.0), frameSize));
        float dy = lumaSrgb(sampleFrame(frame, p + float2(0.0, 1.5), frameSize))
                 - lumaSrgb(sampleFrame(frame, p - float2(0.0, 1.5), frameSize));
        // Higher strength lowers the edge gate (0 % only strongest edges, 100 % finest detail).
        float gate = mix(0.42, 0.06, clamp(u.peakingStrength, 0.0, 1.0));
        if (abs(dx) + abs(dy) > gate) outSrgb = mix(outSrgb, u.peakingColor, 0.86);
    }
    if (u.zebra > 0.0 && level >= u.zebra) {
        float coord = u.zebraDirection < 0.5 ? (p.x + p.y) : (p.x - p.y + u.frameWidth + 4000.0);
        if (fmod(floor(coord / 4.0), 2.0) == 0.0) {
            outSrgb = mix(outSrgb, float3(1.0, 0.82, 0.2), 0.85);
        }
    }
    out.write(float4(outSrgb, 1.0), gid);
}
