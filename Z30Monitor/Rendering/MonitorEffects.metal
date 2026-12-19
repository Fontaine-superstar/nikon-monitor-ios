#include <metal_stdlib>
using namespace metal;

// Monitor effects: LUT, zebra, false colour, focus peaking.
// The 3D LUT lookup and luma scopes are evaluated in non-linear sRGB [0..1], regardless of the
// drawable's working color space. The atlas is a slice-padded 2D texture (1-texel clamped border per
// blue slice) so hardware bilinear filtering cannot bleed across adjacent blue slices.
//
// Focus peaking follows OpenZCine's detector (OpenCineMedia/FocusAssist.swift, Peaking.overlay):
// the sharpness measure is the ratio of a 2×2 Roberts gradient on the raw frame to the same
// gradient on a re-blurred copy (radial blur is what actually changes with focus, edge contrast
// cancels out), gated by the coarse gradient so sensor noise does not read as sharp. It is
// computed per FRAME pixel into a mask texture (three small compute passes); the composite then
// samples that mask bilinearly. The earlier single-pass ±1.5-texel difference marked whole
// bilinear-upsampled blobs at the drawable resolution, which is why it looked coarse.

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
    float peakingStrength; // 0..1 sensitivity (kept for layout compatibility)
    float falseColor;    // 0/1
    float3 peakingColor; // mark RGB
    float3 domainMin;
    float3 domainMax;
    float aspectFill;    // 1 = scale to FILL the drawable (crop edges), 0 = aspect-fit letterbox
};

struct PeakingParams {
    float ratioThreshold; // sharpness ratio gate: low sensitivity 2.30, high 1.90
    float noiseGate;      // coarse-gradient floor: low 0.00522 … high 0.00058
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

// ---------------------------------------------------------------------------------------------
// Peaking detector passes (frame resolution)
// ---------------------------------------------------------------------------------------------

// OpenCineMedia Peaking.reblurWeights: the measured 7-tap separable kernel for a radius-1 blur.
constant float kReblur[7] = { 0.006044, 0.060662, 0.241798, 0.382992, 0.241798, 0.060662, 0.006044 };

static inline float greyAt(texture2d<float, access::read> t, uint2 p, int w, int h) {
    int x = min(max(int(p.x), 0), w - 1);
    int y = min(max(int(p.y), 0), h - 1);
    return lumaSrgb(clamp(t.read(uint2(x, y)).rgb, 0.0, 1.0));
}

// Horizontal then vertical re-blur of the luma plane (separable, edge clamped like
// CIImage.clampedToExtent).
kernel void peakingBlurH(texture2d<float, access::read> src [[texture(0)]],
                         texture2d<float, access::write> dst [[texture(1)]],
                         uint2 gid [[thread_position_in_grid]]) {
    int w = int(src.get_width()), h = int(src.get_height());
    if (int(gid.x) >= w || int(gid.y) >= h) return;
    float sum = 0;
    for (int k = -3; k <= 3; k++) {
        sum += kReblur[k + 3] * greyAt(src, uint2(int(gid.x) + k, int(gid.y)), w, h);
    }
    dst.write(float4(sum, 0, 0, 1), gid);
}

kernel void peakingBlurV(texture2d<float, access::read> src [[texture(0)]],
                         texture2d<float, access::read> frame [[texture(1)]],
                         texture2d<float, access::write> dst [[texture(2)]],
                         constant PeakingParams &prm [[buffer(0)]],
                         uint2 gid [[thread_position_in_grid]]) {
    int w = int(src.get_width()), h = int(src.get_height());
    if (int(gid.x) >= w || int(gid.y) >= h) return;

    // Vertical blur of the horizontal result -> coarse luma plane.
    float coarse[2][2];
    for (int dy = 0; dy < 2; dy++) {
        for (int dx = 0; dx < 2; dx++) {
            int x = min(int(gid.x) + dx, w - 1);
            int y = int(gid.y) + dy;
            float sum = 0;
            for (int k = -3; k <= 3; k++) {
                int yy = min(max(y + k, 0), h - 1);
                sum += kReblur[k + 3] * src.read(uint2(x, yy)).r;
            }
            coarse[dy][dx] = sum;
        }
    }
    float fine[2][2];
    for (int dy = 0; dy < 2; dy++) {
        for (int dx = 0; dx < 2; dx++) {
            fine[dy][dx] = greyAt(frame, uint2(int(gid.x) + dx, int(gid.y) + dy), w, h);
        }
    }
    // Squared Roberts cross on the raw and on the re-blurred plane (OpenCine robertsSquared).
    float fd1 = fine[1][1] - fine[0][0], fd2 = fine[1][0] - fine[0][1];
    float cd1 = coarse[1][1] - coarse[0][0], cd2 = coarse[1][0] - coarse[0][1];
    float f = fd1 * fd1 + fd2 * fd2;
    float c = cd1 * cd1 + cd2 * cd2;

    // Blur-independent sharpness: fine / coarse, saturating at the calibrated ceiling 4.
    float ratio = min(f / max(c, 1e-9), 4.0);
    // Anti-aliased stroke ramp (linear, half width 0.12 ratio units) ...
    float stroke = clamp((ratio - prm.ratioThreshold) / 0.12, 0.0, 1.0);
    // ... gated by coarse magnitude so sensor grain (never lens-blurred, always "sharp") is out.
    float gate = clamp((c - prm.noiseGate * 0.7) / max(prm.noiseGate * 0.3, 1e-12), 0.0, 1.0);
    // The kernel reads +1 in x/y, so the outermost source column/row has no quad.
    float edge = (int(gid.x) >= w - 1 || int(gid.y) >= h - 1) ? 0.0 : 1.0;
    float m = stroke * gate * edge;
    dst.write(float4(m, 0, 0, 1), gid);
}

// False colour as a smooth zone composite (OpenZCine FalseColor / MonitorFalseColorPainting):
// the same six exposure zones as the on-screen legend, but with feathered edges instead of hard
// threshold steps; the untouched base between zones is the neutral tone of the image itself, like
// the reference's grayscale gaps.
static inline float zoneWeight(float v, float lo, float hi, float soft) {
    // 1 inside [lo, hi], fading to 0 over `soft` on each side (smoothstep).
    float a = (lo <= 0.0) ? 1.0 : smoothstep(lo - soft, lo + soft, v);
    float b = (hi >= 1.0) ? 1.0 : (1.0 - smoothstep(hi - soft, hi + soft, v));
    return a * b;
}

static inline float3 falseColorPaint(float level) {
    // Palette and thresholds of the existing 0–10 / 10–40 / 40–55 / 55–75 / 75–95 / 95–100 legend.
    // The 55–75 zone is the neutral one: it is left as the picture's own tone (the grayscale gap
    // between painted bands), and the feathered zone weights cross-fade into it.
    const float3 purple = float3(0.459, 0.169, 0.780); // 0x752BC7
    const float3 blue   = float3(0.161, 0.490, 0.859); // 0x297DDB
    const float3 green  = float3(0.188, 0.761, 0.439); // 0x30C270
    const float3 yellow = float3(1.000, 0.769, 0.110); // 0xFFC41C
    const float3 red    = float3(0.980, 0.231, 0.231); // 0xFA3B3B
    const float soft = 0.008; // half-width of the feathered zone edge (~0.8 IRE)
    float w0 = zoneWeight(level, 0.00, 0.10, soft);
    float w1 = zoneWeight(level, 0.10, 0.40, soft);
    float w2 = zoneWeight(level, 0.40, 0.55, soft);
    float w4 = zoneWeight(level, 0.75, 0.95, soft);
    float w5 = zoneWeight(level, 0.95, 1.00, soft);
    float3 paint = (purple * w0 + blue * w1 + green * w2 + yellow * w4 + red * w5)
                 / max(1.0, w0 + w1 + w2 + w4 + w5);
    float covered = min(1.0, w0 + w1 + w2 + w4 + w5);
    // Outside the painted bands the picture keeps its own neutral tone.
    return paint * covered + float3(level) * (1.0 - covered);
}

// ---------------------------------------------------------------------------------------------
// Composite
// ---------------------------------------------------------------------------------------------

kernel void monitorEffectsKernel(texture2d<float, access::sample> frame [[texture(0)]],
                                 texture2d<float, access::sample> atlas [[texture(1)]],
                                 constant Uniforms &u [[buffer(0)]],
                                 texture2d<float, access::write> out [[texture(2)]],
                                 texture2d<float, access::sample> peakMask [[texture(3)]],
                                 uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= out.get_width() || gid.y >= out.get_height()) return;
    float2 outSize = float2(out.get_width(), out.get_height());
    float2 frameSize = float2(frame.get_width(), frame.get_height());
    // Aspect-fit the frame into the drawable and letterbox the rest (matches
    // FrameOverlay.fittedRect so grid / AF brackets stay aligned). With `aspectFill`
    // (iPad monitor canvas) the frame instead scales to FILL the drawable — the same
    // aspect-fit rule flipped to max — so the canvas shows picture edge to edge with
    // no black bands; the cropped edges are still part of the frame texture and the
    // overlays map through the same rect. Photo export leaves the flag at 0.
    float scale = u.aspectFill > 0.5
        ? max(outSize.x / frameSize.x, outSize.y / frameSize.y)
        : min(outSize.x / frameSize.x, outSize.y / frameSize.y);
    float2 fitted = frameSize * scale;
    float2 origin = (outSize - fitted) * 0.5;
    float2 q = float2(gid) - origin;
    if (u.aspectFill < 0.5 && (q.x < 0.0 || q.y < 0.0 || q.x >= fitted.x || q.y >= fitted.y)) {
        out.write(float4(0.0, 0.0, 0.0, 1.0), gid);
        return;
    }
    // Frame texel coordinates [0..frameWidth] x [0..frameHeight].
    float2 p = clamp(q / scale, float2(0.0), frameSize);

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
        outSrgb = falseColorPaint(level);
    }
    if (u.peaking > 0.5) {
        // Mask is at frame resolution; sample it bilinearly at the frame point.
        float m = peakMask.sample(frameSampler, p / frameSize).r;
        // Dark under-hairline for contrast over bright subject detail, then the stroke colour.
        float under = clamp(m * 1.15, 0.0, 1.0);
        outSrgb = mix(outSrgb, float3(0.04, 0.04, 0.05), under * 0.55);
        outSrgb = mix(outSrgb, u.peakingColor, clamp(m, 0.0, 1.0) * 0.92);
    }
    if (u.zebra > 0.0 && level >= u.zebra) {
        float coord = u.zebraDirection < 0.5 ? (p.x + p.y) : (p.x - p.y + u.frameWidth + 4000.0);
        if (fmod(floor(coord / 4.0), 2.0) == 0.0) {
            outSrgb = mix(outSrgb, float3(1.0, 0.82, 0.2), 0.85);
        }
    }
    out.write(float4(outSrgb, 1.0), gid);
}
