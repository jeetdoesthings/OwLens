#include <metal_stdlib>
using namespace metal;

// Pipeline color model (encode + LUT must match):
//   1) Black/white linearize of 14-bit Bayer (sensor DN → scene-linear ~0–1)
//   2) Bilinear demosaic → camera native RGB (no Display P3 / Rec.709 matrix)
//   3) As-shot WB gains (R/G/B relative to G), CCM = identity
//   4) Log OETF: Log2 or Sony S-Log3 (code values 0–1)
// S-Log3 is NOT Rec.709 gamma. Grade with inverse LUT or S-Log3→Rec.709.

struct DebayerParams {
    int bayerPattern;
    float blackLevel;
    float whiteLevel;
    float4 lscCoefficients;
};

struct DefectPixelParams {
    float shotCoeff;
    float readCoeff;
    float denoiseStrength;
};



static inline float sampleBayerRaw(texture2d<float, access::read> tex, int maxW, int maxH, int x, int y, int dx, int dy) {
    int px = x + dx;
    int py = y + dy;
    // Bayer CFA phase preservation: reflect coordinates across boundaries
    if (px < 0) px = -px;
    else if (px > maxW) px = 2 * maxW - px;
    if (py < 0) py = -py;
    else if (py > maxH) py = 2 * maxH - py;
    // A single reflection is sufficient for the normal ±2 taps on sensors
    // at least three pixels wide/high. Clamp degenerate test textures too.
    return tex.read(uint2(clamp(px, 0, maxW), clamp(py, 0, maxH))).r;
}

static inline void correctDefectPixelsBody(
    texture2d<float, access::read> src,
    texture2d<float, access::write> dst,
    constant DebayerParams &params,
    constant DefectPixelParams &noise,
    uint2 gid)
{
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;

    float center = src.read(gid).r;
    float signalNorm = saturate((center - params.blackLevel) / max(params.whiteLevel - params.blackLevel, 1e-6f));
    // Fade ordinary correction out in highlights; treat strongly isolated
    // saturation separately below.
    if (noise.denoiseStrength <= 0.001f ||
        (signalNorm >= 0.80f && signalNorm < 0.95f)) {
        dst.write(float4(center, 0.0f, 0.0f, 1.0f), gid);
        return;
    }

    // Direct O(1) unrolled sampling of true same-color Bayer neighbors (distance 2 cross)
    // with boundary reflection preserving exact Bayer CFA phase parity.
    int w = int(src.get_width()) - 1;
    int h = int(src.get_height()) - 1;
    int x = int(gid.x);
    int y = int(gid.y);

    float n0 = sampleBayerRaw(src, w, h, x, y, -2,  0);
    float n1 = sampleBayerRaw(src, w, h, x, y,  2,  0);
    float n2 = sampleBayerRaw(src, w, h, x, y,  0, -2);
    float n3 = sampleBayerRaw(src, w, h, x, y,  0,  2);

    // Preserve ordinary highlights. A saturated sensel surrounded by eight
    // much darker sensels is a conservative candidate for a stuck pixel.
    // A single-frame filter cannot distinguish every subpixel specular from
    // a defect; require strong isolation and leave all other highlights alone.
    if (signalNorm >= 0.80f) {
        float corrected = center;
        if (signalNorm >= 0.95f && x >= 2 && y >= 2 && x <= w - 2 && y <= h - 2) {
            float nearbyMax = max(max(n0, n1), max(n2, n3));
            float invRange = 1.0f / max(params.whiteLevel - params.blackLevel, 1e-6f);
            if ((nearbyMax - params.blackLevel) * invRange < 0.25f) {
                nearbyMax = max(nearbyMax, max(
                    max(sampleBayerRaw(src, w, h, x, y, -1, 0), sampleBayerRaw(src, w, h, x, y, 1, 0)),
                    max(sampleBayerRaw(src, w, h, x, y, 0, -1), sampleBayerRaw(src, w, h, x, y, 0, 1))));
                float nearbyNorm = (nearbyMax - params.blackLevel) * invRange;
                float isolation = 1.0f - smoothstep(0.15f, 0.25f, nearbyNorm);
                float saturation = smoothstep(0.95f, 0.995f, signalNorm);
                corrected = mix(center, 0.25f * (n0 + n1 + n2 + n3),
                                isolation * saturation * saturate(noise.denoiseStrength));
            }
        }
        dst.write(float4(corrected, 0.0f, 0.0f, 1.0f), gid);
        return;
    }

    // Fast 4-element sorting network: 5 min/max operations, zero loops, zero register spills
    float min01 = min(n0, n1);
    float max01 = max(n0, n1);
    float min23 = min(n2, n3);
    float max23 = max(n2, n3);
    float midLo = max(min01, min23);
    float midHi = min(max01, max23);
    float median = 0.5f * (midLo + midHi);

    float sigmaRaw = sqrt(noise.shotCoeff * signalNorm + noise.readCoeff) * params.whiteLevel;
    float threshold = (5.0f / max(noise.denoiseStrength, 0.2f)) * max(sigmaRaw, 1e-3f);

    float correction = smoothstep(threshold, 1.5f * threshold, abs(center - median));
    correction *= 1.0f - smoothstep(0.45f, 0.80f, signalNorm);
    float out = mix(center, median, correction);
    dst.write(float4(out, 0.0f, 0.0f, 1.0f), gid);
}

kernel void correctDefectPixelsBayer(
    texture2d<float, access::read> src [[texture(0)]],
    texture2d<float, access::write> dst [[texture(1)]],
    constant DebayerParams &params [[buffer(0)]],
    constant DefectPixelParams &noise [[buffer(1)]],
    uint2 gid [[thread_position_in_grid]])
{
    correctDefectPixelsBody(src, dst, params, noise, gid);
}

// Absolute Bayer coordinates and full-sized source/destination preserve
// reflection, correction arithmetic and the R16Unorm quantization boundary.
kernel void correctDefectPixelsRegion(
    texture2d<float, access::read> src [[texture(0)]],
    texture2d<float, access::write> dst [[texture(1)]],
    constant DebayerParams &params [[buffer(0)]],
    constant DefectPixelParams &noise [[buffer(1)]],
    constant uint2 &origin [[buffer(2)]],
    uint2 gid [[thread_position_in_grid]])
{
    correctDefectPixelsBody(src, dst, params, noise, gid + origin);
}

// True 2x2 CFA-preserving binning: preserves RGGB/GRBG/GBRG/BGGR phase
// by averaging 2x2 subpixels of the exact same color in each 4x4 block.
kernel void binBayerCFA(
    texture2d<float, access::read> src [[texture(0)]],
    texture2d<float, access::write> dst [[texture(1)]],
    uint2 gid [[thread_position_in_grid]])
{
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
    int x = int(gid.x);
    int y = int(gid.y);

    int w = int(src.get_width()) - 1;
    int h = int(src.get_height()) - 1;

    int sx0 = min(2 * x - (x & 1), w);
    int sx1 = min(sx0 + 2, w);
    int sy0 = min(2 * y - (y & 1), h);
    int sy1 = min(sy0 + 2, h);

    float s00 = src.read(uint2(sx0, sy0)).r;
    float s10 = src.read(uint2(sx1, sy0)).r;
    float s01 = src.read(uint2(sx0, sy1)).r;
    float s11 = src.read(uint2(sx1, sy1)).r;

    float v = 0.25f * (s00 + s10 + s01 + s11);
    dst.write(float4(v, 0.0f, 0.0f, 1.0f), gid);
}


// Official manufacturer log transfer functions.
//
// IMPORTANT: the input is scene-linear reflectance, not a gain-adjusted sensor value.
// 18% middle gray must arrive as exactly 0.18 here.  Apple Log 2 then maps it to
// 0.488272 (48.8% IRE) and S-Log3 maps it to 420/1023 (41.1% IRE), exactly as the
// published white papers specify.  Do not apply a sensor-to-scene pre-gain and do
// not add a rational highlight shoulder: Apple Log 2 already carries 12.0x scene
// reflectance (12.0 -> 1.0), and S-Log3 already carries its own published range.
static inline float3 encodeLogCurve(float3 rgb, int curveType) {
    if (curveType == 0) {
        return saturate(rgb);
    }

    if (curveType == 3) {
        // Apple Log 2 published OETF (Apple Log Profile White Paper)
        // Transfer function on scene-linear reflectance (18% mid grey ≈ 0.18)
        constexpr float r0 = -0.05641088f;
        constexpr float rt = 0.01f;
        constexpr float c  = 47.28711236f;
        constexpr float beta  = 0.00964052f;
        constexpr float gamma = 0.08550479f;
        constexpr float delta = 0.69336945f;

        float3 result;
        for (int i = 0; i < 3; i++) {
            float r = rgb[i];
            if (r < r0) {
                result[i] = 0.0f;
            } else if (r < rt) {
                float diff = r - r0;
                result[i] = c * diff * diff;
            } else {
                result[i] = gamma * metal::log2(r + beta) + delta;
            }
        }
        return saturate(result);
    }

    // Sony S-Log3 published OETF on scene-linear (18% mid grey ≈ 0.18)
    // Pre-evaluated compile-time quotients map runtime divisions into single-cycle FMA.
    constexpr float kScale = 261.5f / 1023.0f;
    constexpr float kOffset = 420.0f / 1023.0f;
    constexpr float kInv19 = 1.0f / 0.19f;
    constexpr float kSlope = (171.2102946929f - 95.0f) / (0.01125f * 1023.0f);
    constexpr float kPedestal = 95.0f / 1023.0f;

    float3 result;
    for (int i = 0; i < 3; i++) {
        float lin = rgb[i];
        if (lin >= 0.01125f) {
            result[i] = metal::fma(metal::log10((lin + 0.01f) * kInv19), kScale, kOffset);
        } else {
            result[i] = metal::fma(lin, kSlope, kPedestal);
        }
    }
    return saturate(result);
}


// ──────────────────────────────────────────────────────────────────────
// FUSED: demosaic + WB + log in ONE kernel (eliminates 2 texture
// round-trips and 2 encoder dispatches per frame).
// ──────────────────────────────────────────────────────────────────────

struct FusedParams {
    int   bayerPattern;
    float blackLevel;
    float whiteLevel;
    int   curveType;
    float3 wbGains;
    float4 lscCoefficients;
    float greenBalance;
    float headroomScale;  // Retained for layout compatibility; curves are now anchored to official OETFs.
};

struct LSCParams {
    float radialR;
    float radialG;
    float radialB;
    float radial4R;
    float radial4G;
    float radial4B;
    float azimuthR;
    float azimuthG;
    float azimuthB;
    float radialRolloff;
    float outputScale;
    int   useGainMap;
    float4 gainMapScaleOffset;
};


struct BayerNeighborhood {
    float c00, cN1, cS1, cE1, cW1, cN2, cS2, cE2, cW2, cNE, cNW, cSE, cSW;
};

static inline BayerNeighborhood fetchBayerNeighborhood(texture2d<float, access::read> rawTexture, int maxW, int maxH, int x, int y) {
    BayerNeighborhood nb;
    if (x >= 2 && x <= maxW - 2 && y >= 2 && y <= maxH - 2) {
        uint2 u = uint2(x, y);
        nb.c00 = rawTexture.read(u).r;
        nb.cN1 = rawTexture.read(uint2(x, y - 1)).r;
        nb.cS1 = rawTexture.read(uint2(x, y + 1)).r;
        nb.cE1 = rawTexture.read(uint2(x + 1, y)).r;
        nb.cW1 = rawTexture.read(uint2(x - 1, y)).r;
        nb.cN2 = rawTexture.read(uint2(x, y - 2)).r;
        nb.cS2 = rawTexture.read(uint2(x, y + 2)).r;
        nb.cE2 = rawTexture.read(uint2(x + 2, y)).r;
        nb.cW2 = rawTexture.read(uint2(x - 2, y)).r;
        nb.cNE = rawTexture.read(uint2(x + 1, y - 1)).r;
        nb.cNW = rawTexture.read(uint2(x - 1, y - 1)).r;
        nb.cSE = rawTexture.read(uint2(x + 1, y + 1)).r;
        nb.cSW = rawTexture.read(uint2(x - 1, y + 1)).r;
    } else {
        nb.c00 = sampleBayerRaw(rawTexture, maxW, maxH, x, y, 0, 0);
        nb.cN1 = sampleBayerRaw(rawTexture, maxW, maxH, x, y, 0, -1);
        nb.cS1 = sampleBayerRaw(rawTexture, maxW, maxH, x, y, 0, 1);
        nb.cE1 = sampleBayerRaw(rawTexture, maxW, maxH, x, y, 1, 0);
        nb.cW1 = sampleBayerRaw(rawTexture, maxW, maxH, x, y, -1, 0);
        nb.cN2 = sampleBayerRaw(rawTexture, maxW, maxH, x, y, 0, -2);
        nb.cS2 = sampleBayerRaw(rawTexture, maxW, maxH, x, y, 0, 2);
        nb.cE2 = sampleBayerRaw(rawTexture, maxW, maxH, x, y, 2, 0);
        nb.cW2 = sampleBayerRaw(rawTexture, maxW, maxH, x, y, -2, 0);
        nb.cNE = sampleBayerRaw(rawTexture, maxW, maxH, x, y, 1, -1);
        nb.cNW = sampleBayerRaw(rawTexture, maxW, maxH, x, y, -1, -1);
        nb.cSE = sampleBayerRaw(rawTexture, maxW, maxH, x, y, 1, 1);
        nb.cSW = sampleBayerRaw(rawTexture, maxW, maxH, x, y, -1, 1);
    }
    return nb;
}


// ──────────────────────────────────────────────────────────────────────
// FUSED: demosaic + LSC + WB + CCM in ONE kernel, outputting scene-linear RGB.
// Used for all recording and live viewfinder preview paths.
// Eliminates intermediate passes and ~196 MB/frame of memory traffic.
// Log encoding happens later, after crop/scale and scene-linear sharpening.
// ──────────────────────────────────────────────────────────────────────
static inline void debayerFusedBody(
    texture2d<float, access::read> rawTexture,
    texture2d<float, access::write> outTexture,
    texture2d<float, access::sample> gainMapTexture,
    constant FusedParams &params, constant LSCParams &lsc,
    constant float3x3 &colorMatrix, uint2 gid)
{
    if (gid.x >= outTexture.get_width() || gid.y >= outTexture.get_height()) return;

    int x = int(gid.x);
    int y = int(gid.y);
    float outW = float(outTexture.get_width());
    float outH = float(outTexture.get_height());

    int pattern = params.bayerPattern;
    bool xEven = ((x ^ pattern) & 1) == 0;
    bool yEven = ((y ^ (pattern >> 1)) & 1) == 0;

    float black = params.blackLevel;
    float white = params.whiteLevel;
    float invDenom = 1.0f / max(white - black, 1e-6f);
    int maxW = int(rawTexture.get_width()) - 1;
    int maxH = int(rawTexture.get_height()) - 1;

    // ── Pre-WB Bayer Neighborhood Fetch ──
    BayerNeighborhood nb = fetchBayerNeighborhood(rawTexture, maxW, maxH, x, y);

    // Measure true physical sensor saturation before WB and LSC
    float rawMaxDN = max(nb.c00, max(max(nb.cN1, nb.cS1), max(nb.cE1, nb.cW1)));
    float rawPeak = saturate((rawMaxDN - black) * invDenom);

    // Optional factory 2D DNG GainMap (per CFA plane R, Gr, Gb, B) applied before demosaicing
    // so both vignette falloff and per-channel color shading are equalized prior to interpolation.
    float4 gm = float4(1.0f);
    if (lsc.useGainMap != 0) {
        float2 sensorUV = float2(float(x) + 0.5f, float(y) + 0.5f) / float2(outW, outH);
        float2 gmUV = sensorUV * lsc.gainMapScaleOffset.xy + lsc.gainMapScaleOffset.zw;
        constexpr sampler gmSampler(coord::normalized, address::clamp_to_edge, filter::linear);
        gm = max(gainMapTexture.sample(gmSampler, gmUV), float4(0.1f));
    }

    // ── Pre-WB + LSC Malvar-He-Cutler Channel Scaling ──
    // Determine CFA channel gains for the 4 neighborhood parity groups
    float3 channelScale = float3(params.wbGains.r, params.greenBalance * params.wbGains.g, params.wbGains.b) * invDenom;
    float gmR  = gm.r;
    float gmGr = gm.g;
    float gmGb = gm.b;
    float gmB  = gm.a;
    float cGain, hGain, vGain, dGain;
    if (xEven == yEven) {
        cGain = yEven ? (channelScale.r * gmR) : (channelScale.b * gmB);
        hGain = channelScale.g * (yEven ? gmGr : gmGb);
        vGain = channelScale.g * (yEven ? gmGb : gmGr);
        dGain = yEven ? (channelScale.b * gmB) : (channelScale.r * gmR);
    } else {
        cGain = channelScale.g * (yEven ? gmGr : gmGb);
        hGain = yEven ? (channelScale.r * gmR) : (channelScale.b * gmB);
        vGain = yEven ? (channelScale.b * gmB) : (channelScale.r * gmR);
        dGain = channelScale.g * (yEven ? gmGb : gmGr);
    }

    nb.c00 = (nb.c00 - black) * cGain;
    nb.cN2 = (nb.cN2 - black) * cGain;
    nb.cS2 = (nb.cS2 - black) * cGain;
    nb.cE2 = (nb.cE2 - black) * cGain;
    nb.cW2 = (nb.cW2 - black) * cGain;

    nb.cE1 = (nb.cE1 - black) * hGain;
    nb.cW1 = (nb.cW1 - black) * hGain;

    nb.cN1 = (nb.cN1 - black) * vGain;
    nb.cS1 = (nb.cS1 - black) * vGain;

    nb.cNE = (nb.cNE - black) * dGain;
    nb.cNW = (nb.cNW - black) * dGain;
    nb.cSE = (nb.cSE - black) * dGain;
    nb.cSW = (nb.cSW - black) * dGain;

    // ── Directional Demosaic (Malvar-He-Cutler) on WB-equalized gradients ──
    float r, g, b;
    if (xEven == yEven) {
        float G_at_RB = (2.0f * (nb.cN1 + nb.cS1 + nb.cE1 + nb.cW1) + 4.0f * nb.c00 - (nb.cN2 + nb.cS2 + nb.cE2 + nb.cW2)) * 0.125f;
        float Color_at_Diag = (2.0f * (nb.cNE + nb.cNW + nb.cSE + nb.cSW) + 6.0f * nb.c00 - 1.5f * (nb.cN2 + nb.cS2 + nb.cE2 + nb.cW2)) * 0.125f;
        if (yEven) {
            r = nb.c00; g = G_at_RB; b = Color_at_Diag;
        } else {
            b = nb.c00; g = G_at_RB; r = Color_at_Diag;
        }
    } else {
        float Color_at_G_H = (4.0f * (nb.cE1 + nb.cW1) + 5.0f * nb.c00 - (nb.cE2 + nb.cW2) + 0.5f * (nb.cN2 + nb.cS2) - (nb.cNE + nb.cNW + nb.cSE + nb.cSW)) * 0.125f;
        float Color_at_G_V = (4.0f * (nb.cN1 + nb.cS1) + 5.0f * nb.c00 - (nb.cN2 + nb.cS2) + 0.5f * (nb.cE2 + nb.cW2) - (nb.cNE + nb.cNW + nb.cSE + nb.cSW)) * 0.125f;
        if (yEven) {
            r = Color_at_G_H; g = nb.c00; b = Color_at_G_V;
        } else {
            b = Color_at_G_H; g = nb.c00; r = Color_at_G_V;
        }
    }

    float3 gain = float3(1.0f);
    if (lsc.useGainMap == 0) {
        // Fallback polynomial lens shading correction in uncropped sensor coordinates.
        float dx = float(x) + 0.5f - 0.5f * outW;
        float dy = float(y) + 0.5f - 0.5f * outH;
        float invCornerDistSq = 4.0f / max(outW * outW + outH * outH, 1e-4f);
        float rNormSq = (dx * dx + dy * dy) * invCornerDistSq;

        float3 alphaGain = float3(lsc.radialR, lsc.radialG, lsc.radialB);
        float3 baseGain = float3(1.0f) + alphaGain * rNormSq;
        gain = baseGain * baseGain;
        if (lsc.radial4R != 0.0f || lsc.radial4G != 0.0f || lsc.radial4B != 0.0f) {
            gain += float3(lsc.radial4R, lsc.radial4G, lsc.radial4B) * (rNormSq * rNormSq);
        }
        if (lsc.radialRolloff > 0.0f) {
            gain = 1.0f + (gain - 1.0f) / (1.0f + lsc.radialRolloff * rNormSq);
        }
        if (lsc.azimuthR != 0.0f || lsc.azimuthG != 0.0f || lsc.azimuthB != 0.0f) {
            float cos2Theta = (dx * dx - dy * dy) / max(dx * dx + dy * dy, 1e-6f);
            gain += float3(lsc.azimuthR, lsc.azimuthG, lsc.azimuthB) * cos2Theta;
        }
    }
    // Cap at 16x reflectance so Apple Log 2's full 12x highlight range survives the CCM;
    // the old 8x clamp silently clipped the top ~0.6 stop of speculars.
    float3 rgb = min(float3(r, g, b) * gain, float3(16.0f));

    // ── Color Correction Matrix (Sensor Native → Target Gamut e.g. BT.2020) ──
    rgb = colorMatrix * rgb;
    // Preserve signed scene-linear values through the gamut transform.
    // Both log curves have defined encoding below zero reflectance.

    // ── Highlight White-Point Neutralization (Anti-Magenta / Anti-Cyan) ──
    // When physical sensor photosites approach saturation, Green clips
    // before Red or Blue, while digital White Balance multipliers (up to 4.5x on Blue, 2.5x on Red)
    // boost the unclipped photosites. Post-CCM, this imbalance produces severe magenta or cyan
    // tinting in specular highlights.
    // We smoothly roll off chrominance as photosites saturate, converging blown-out light
    // sources, reflections, lamps, and sun to pure neutral white (R = G = B).
    if (rawPeak > 0.78f) {
        float desat = smoothstep(0.78f, 0.998f, rawPeak);
        // Use luminance in the output gamut. Retaining luminance prevents
        // a changing largest RGB channel from pumping highlight brightness.
        float3 weights = params.curveType == 3
            ? float3(0.270410f, 0.816097f, -0.086507f)
            : (params.curveType == 4 ? float3(0.215075820f, 0.885068502f, -0.100144322f)
            : float3(0.2126f, 0.7152f, 0.0722f));
        float lum = max(0.0f, dot(rgb, weights));
        rgb = mix(rgb, float3(lum), desat);
    }

    // Fade the display-only zebra mask across the clipping threshold.
    float alpha = 1.0f - smoothstep(0.975f, 0.995f, rawPeak);

    // ── Output scene-linear RGB ──
    // Log encoding is performed after crop/scale in the dedicated encodeLogCurve kernel.
    // Keeping this pass linear means the OETF always receives true scene reflectance
    // (18% gray = 0.18), with no artificial tinting or sharpening.
    outTexture.write(float4(rgb * lsc.outputScale, alpha), gid);
}

kernel void debayerFusedLog(
    texture2d<float, access::read> rawTexture [[texture(0)]],
    texture2d<float, access::write> outTexture [[texture(1)]],
    texture2d<float, access::sample> gainMapTexture [[texture(2)]],
    constant FusedParams &params [[buffer(0)]], constant LSCParams &lsc [[buffer(1)]],
    constant float3x3 &colorMatrix [[buffer(2)]], uint2 gid [[thread_position_in_grid]])
{
    debayerFusedBody(rawTexture, outTexture, gainMapTexture, params, lsc, colorMatrix, gid);
}

// Keep the full sensor texture and absolute coordinates: CFA parity, gain
// map UVs, optical shading and boundary reflection remain unchanged.
kernel void debayerFusedRegion(
    texture2d<float, access::read> rawTexture [[texture(0)]],
    texture2d<float, access::write> outTexture [[texture(1)]],
    texture2d<float, access::sample> gainMapTexture [[texture(2)]],
    constant FusedParams &params [[buffer(0)]], constant LSCParams &lsc [[buffer(1)]],
    constant float3x3 &colorMatrix [[buffer(2)]], constant uint2 &origin [[buffer(3)]],
    uint2 gid [[thread_position_in_grid]])
{
    debayerFusedBody(rawTexture, outTexture, gainMapTexture, params, lsc, colorMatrix, gid + origin);
}

// ──────────────────────────────────────────────────────────────────────
// ULTRA-FAST 1-TAP FORMAT CONVERSION: rgba16Float -> bgra8Unorm.
// Used strictly for the live screen viewfinder (MTKView).
// ──────────────────────────────────────────────────────────────────────
kernel void convertRgba16FloatToBgra8(
    texture2d<float, access::read>  src [[texture(0)]],
    texture2d<float, access::write> dst [[texture(1)]],
    uint2 gid [[thread_position_in_grid]])
{
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
    dst.write(src.read(gid), gid);
}

// CVPixelBuffer x420/x422 stores the 10-bit sample in bits 15:6.
// Quantize in the 10-bit domain before converting to a 16-bit UNORM.
static inline float pack10VideoRange(float code) {
    return round(code) * (64.0f / 65535.0f);
}

// ──────────────────────────────────────────────────────────────────────
// 10-BIT YCBCR 4:2:0 ENCODING: rgba16Float -> 420YpCbCr10BiPlanar
// Converts linear or log RGB directly to ITU-R BT.2020 10-bit Video Range:
//   Plane 0 (Y):  .r16Unorm, width x height
//   Plane 1 (UV): .rg16Unorm, (width/2) x (height/2)
// Dispatched over (width/2) x (height/2) grid:
//   1 thread per 2x2 block -> writes 4 luma pixels and 1 interleaved chroma pixel.
// ──────────────────────────────────────────────────────────────────────
kernel void convertRgbTo420YpCbCr10(
    texture2d<float, access::read>  srcRGB    [[texture(0)]],
    texture2d<float, access::write> dstY      [[texture(1)]],
    texture2d<float, access::write> dstUV     [[texture(2)]],
    constant int                   &curveType [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]])
{
    uint uvW = dstUV.get_width();
    uint uvH = dstUV.get_height();
    if (gid.x >= uvW || gid.y >= uvH) return;

    uint baseX = gid.x * 2u;
    uint baseY = gid.y * 2u;
    uint srcW = srcRGB.get_width();
    uint srcH = srcRGB.get_height();

    // Sample 2x2 block with edge clamping
    float3 p00, p10, p01, p11;
    if (baseX + 1u < srcW && baseY + 1u < srcH) {
        p00 = srcRGB.read(uint2(baseX,      baseY)).rgb;
        p10 = srcRGB.read(uint2(baseX + 1u, baseY)).rgb;
        p01 = srcRGB.read(uint2(baseX,      baseY + 1u)).rgb;
        p11 = srcRGB.read(uint2(baseX + 1u, baseY + 1u)).rgb;
    } else {
        p00 = srcRGB.read(uint2(min(baseX,      srcW - 1u), min(baseY,      srcH - 1u))).rgb;
        p10 = srcRGB.read(uint2(min(baseX + 1u, srcW - 1u), min(baseY,      srcH - 1u))).rgb;
        p01 = srcRGB.read(uint2(min(baseX,      srcW - 1u), min(baseY + 1u, srcH - 1u))).rgb;
        p11 = srcRGB.read(uint2(min(baseX + 1u, srcW - 1u), min(baseY + 1u, srcH - 1u))).rgb;
    }

    // BT.2020 NCL Y'CbCr transport for every log RGB gamut. The
    // coefficients describe packing, not the scene RGB primaries.
    constexpr float3 wY = float3(0.2627f, 0.6780f, 0.0593f);
    float y00 = dot(p00, wY);
    float y10 = dot(p10, wY);
    float y01 = dot(p01, wY);
    float y11 = dot(p11, wY);

    // 10-bit Video Range quantization (SMPTE / ITU standard):
    // Y: 64 to 940 (range = 876) -> [64..940] / 65535 * 64
    // Cb, Cr: 64 to 960 (range = 896, center = 512) -> [64..960] / 65535 * 64
    constexpr float kScaleY = 876.0f;
    constexpr float kOffsetY = 64.0f;
    constexpr float kScaleC = 896.0f;
    constexpr float kOffsetC = 512.0f;
    constexpr float kInvChromaB = 1.0f / 1.8814f;
    constexpr float kInvChromaR = 1.0f / 1.4746f;

    float normY00 = pack10VideoRange(metal::fma(saturate(y00), kScaleY, kOffsetY));
    float normY10 = pack10VideoRange(metal::fma(saturate(y10), kScaleY, kOffsetY));
    float normY01 = pack10VideoRange(metal::fma(saturate(y01), kScaleY, kOffsetY));
    float normY11 = pack10VideoRange(metal::fma(saturate(y11), kScaleY, kOffsetY));

    uint dstYW = dstY.get_width();
    uint dstYH = dstY.get_height();
    if (baseX + 1u < dstYW && baseY + 1u < dstYH) {
        dstY.write(float4(normY00, 0.0f, 0.0f, 1.0f), uint2(baseX, baseY));
        dstY.write(float4(normY10, 0.0f, 0.0f, 1.0f), uint2(baseX + 1u, baseY));
        dstY.write(float4(normY01, 0.0f, 0.0f, 1.0f), uint2(baseX, baseY + 1u));
        dstY.write(float4(normY11, 0.0f, 0.0f, 1.0f), uint2(baseX + 1u, baseY + 1u));
    } else {
        if (baseX < dstYW && baseY < dstYH) {
            dstY.write(float4(normY00, 0.0f, 0.0f, 1.0f), uint2(baseX, baseY));
        }
        if (baseX + 1u < dstYW && baseY < dstYH) {
            dstY.write(float4(normY10, 0.0f, 0.0f, 1.0f), uint2(baseX + 1u, baseY));
        }
        if (baseX < dstYW && baseY + 1u < dstYH) {
            dstY.write(float4(normY01, 0.0f, 0.0f, 1.0f), uint2(baseX, baseY + 1u));
        }
        if (baseX + 1u < dstYW && baseY + 1u < dstYH) {
            dstY.write(float4(normY11, 0.0f, 0.0f, 1.0f), uint2(baseX + 1u, baseY + 1u));
        }
    }

    // ITU-R BT.2020 / HEVC Type 0 horizontally left-cosited chroma sampling:
    // Aligns chroma phase with the left luma column (x = 0, y = 0.5) to eliminate
    // 0.5-pixel color fringing on high-contrast vertical transitions.
    float3 avgRGB = 0.375f * (p00 + p01) + 0.125f * (p10 + p11);
    float avgY = 0.375f * (y00 + y01) + 0.125f * (y10 + y11);
    float cb = (avgRGB.b - avgY) * kInvChromaB;
    float cr = (avgRGB.r - avgY) * kInvChromaR;

    // Preserve log shadow chroma, including values below the black pedestal.
    // Noise reduction belongs upstream; gating here discards signed log colour.

    float normCb = pack10VideoRange(metal::fma(clamp(cb, -0.5f, 0.5f), kScaleC, kOffsetC));
    float normCr = pack10VideoRange(metal::fma(clamp(cr, -0.5f, 0.5f), kScaleC, kOffsetC));

    dstUV.write(float4(normCb, normCr, 0.0f, 1.0f), gid);
}

// ──────────────────────────────────────────────────────────────────────
// 10-BIT YCBCR 4:2:2 ENCODING: rgba16Float -> 422YpCbCr10BiPlanar
// Required for Apple ProRes 422 / 422 HQ (10-bit intra-frame, 4:2:2).
//   Plane 0 (Y):  .r16Unorm, width x height
//   Plane 1 (UV): .rg16Unorm, (width/2) x height
// Dispatched over (width/2) x height grid: one thread writes two luma samples
// and one horizontally co-sited chroma pair.  Vertical chroma is full resolution,
// so no 4:2:0 macroblock chroma quantisation can occur.
// ──────────────────────────────────────────────────────────────────────
kernel void convertRgbTo422YpCbCr10(
    texture2d<float, access::read>  srcRGB    [[texture(0)]],
    texture2d<float, access::write> dstY      [[texture(1)]],
    texture2d<float, access::write> dstUV     [[texture(2)]],
    constant int                   &curveType [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]])
{
    uint uvW = dstUV.get_width();
    uint uvH = dstUV.get_height();
    if (gid.x >= uvW || gid.y >= uvH) return;

    uint srcW = srcRGB.get_width();
    uint srcH = srcRGB.get_height();
    if (srcW == 0 || srcH == 0) return;

    uint y = min(gid.y, srcH - 1u);
    uint x0 = min(gid.x * 2u, srcW - 1u);
    uint x1 = min(x0 + 1u, srcW - 1u);

    float3 p0 = srcRGB.read(uint2(x0, y)).rgb;
    float3 p1 = srcRGB.read(uint2(x1, y)).rgb;

    // BT.2020 for log masters; Rec.709 for the linear debug path (matching its metadata).
    bool is709 = (curveType == 0);
    float3 wY = is709 ? float3(0.2126f, 0.7152f, 0.0722f) : float3(0.2627f, 0.6780f, 0.0593f);
    float y0 = dot(p0, wY);
    float y1 = dot(p1, wY);

    constexpr float kScaleY = 876.0f;
    constexpr float kOffsetY = 64.0f;
    constexpr float kScaleC = 896.0f;
    constexpr float kOffsetC = 512.0f;
    float kInvChromaB = is709 ? (1.0f / 1.8556f) : (1.0f / 1.8814f);
    float kInvChromaR = is709 ? (1.0f / 1.5748f) : (1.0f / 1.4746f);

    uint dstYW = dstY.get_width();
    uint dstYH = dstY.get_height();
    if (x0 < dstYW && y < dstYH) {
        dstY.write(float4(pack10VideoRange(metal::fma(saturate(y0), kScaleY, kOffsetY)), 0.0f, 0.0f, 1.0f), uint2(x0, y));
    }
    if (x1 < dstYW && y < dstYH && x1 != x0) {
        dstY.write(float4(pack10VideoRange(metal::fma(saturate(y1), kScaleY, kOffsetY)), 0.0f, 0.0f, 1.0f), uint2(x1, y));
    }

    // Horizontally co-sited chroma: average the two luma columns covered by this sample.
    float3 avgRGB = 0.5f * (p0 + p1);
    float avgY = 0.5f * (y0 + y1);
    float cb = (avgRGB.b - avgY) * kInvChromaB;
    float cr = (avgRGB.r - avgY) * kInvChromaR;

    // As in 4:2:0, retain signed log shadow chroma.
    float normCb = pack10VideoRange(metal::fma(clamp(cb, -0.5f, 0.5f), kScaleC, kOffsetC));
    float normCr = pack10VideoRange(metal::fma(clamp(cr, -0.5f, 0.5f), kScaleC, kOffsetC));
    dstUV.write(float4(normCb, normCr, 0.0f, 1.0f), gid);
}

struct VertexOut {
    float4 position [[position]];
};

vertex VertexOut fullscreenVertex(uint vertexID [[vertex_id]]) {
    VertexOut out;
    float2 pos = float2((vertexID << 1) & 2, vertexID & 2);
    out.position = float4(pos * float2(2.0, -2.0) + float2(-1.0, 1.0), 0.0, 1.0);
    return out;
}

struct DisplayUniforms {
    int2 destOffset;
    int2 destSize;
    int  showClipping;
    int  showFocusPeaking;
    int  overlayOnly;
    int  showDisplayLUT;
    int  curveType;
    int  flip180;
    float zebraThreshold;
    int peakingColor;
    int peakingSensitivity;
    int falseColor;
    float magnification;
    int lutSize;
    float lutIntensity;
    int lutHasCustom;
    int lutPadding0;
    int lutPadding1;
    float4 lutDomainMin;
    float4 lutDomainMax;
};

// Alpha stores the inverse sensor clipping mask. Unlike RGB, it must not be
// averaged away by downsampling. Inspect the texels covered by this pixel,
// including partial coverage at the image edges.
static inline float minimumClippingAlpha(texture2d<float, access::sample> tex,
                                         float2 center, float2 footprint) {
    int2 last = int2(tex.get_width(), tex.get_height()) - 1;
    float2 halfFootprint = 0.5f * footprint;
    int2 lo = clamp(int2(floor(center - halfFootprint)), int2(0), last);
    int2 hi = clamp(int2(ceil(center + halfFootprint)) - 1, lo, last);
    float a = 1.0f;
    for (int y = lo.y; y <= hi.y; ++y) {
        for (int x = lo.x; x <= hi.x; ++x) {
            a = min(a, tex.read(uint2(x, y)).a);
            if (a <= 0.0f) return 0.0f;
        }
    }
    return saturate(a);
}

fragment float4 displayFragment(
    VertexOut in [[stage_in]],
    texture2d<float> tex [[texture(0)]],
    texture3d<float> lutTex [[texture(1)]],
    constant DisplayUniforms &uniforms [[buffer(0)]]
) {
    float2 uv = float2(in.position.x - uniforms.destOffset.x, in.position.y - uniforms.destOffset.y) / float2(uniforms.destSize);
    if (uv.x < 0.0 || uv.x > 1.0 || uv.y < 0.0 || uv.y > 1.0) {
        return uniforms.overlayOnly > 0 ? float4(0.0, 0.0, 0.0, 0.0) : float4(0.0, 0.0, 0.0, 1.0);
    }
    if (uniforms.flip180 != 0) {
        uv = 1.0f - uv;
    }
    float magnification = max(1.0f, uniforms.magnification);
    if (magnification > 1.0f) {
        uv = (uv - 0.5f) / magnification + 0.5f;
    }
    
    constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
    float4 color = tex.sample(s, uv);
    
    float clipStrength = 0.0f;
    if (uniforms.showClipping > 0) {
        float2 sourceSize = float2(tex.get_width(), tex.get_height());
        float2 footprint = sourceSize / (float2(uniforms.destSize) * magnification);
        float maskAlpha = color.a <= 0.0f ? 0.0f : minimumClippingAlpha(tex, uv * sourceSize, footprint);
        clipStrength = saturate(1.0f - min(color.a, maskAlpha));
        // Also catch clipping at the actual encoded ceiling, independently
        // of whether the sensor reached its DNG white level.
        float encodedPeak = max(color.r, max(color.g, color.b));
        clipStrength = max(clipStrength, smoothstep(0.995f, 1.0f, encodedPeak));
    }
    
    float3 finalColor = color.rgb;

    // ── Viewfinder Rec.709 Display Transform ──
    // This is deliberately a color transform, not a contrast-only display LUT:
    // log code -> linear BT.2020 -> linear BT.709 -> Rec.709 OETF. It is exact
    // for values that fit SDR. Values outside the Rec.709 display gamut/range are
    // clipped here; an aesthetic highlight roll-off belongs in a separate monitor
    // LUT and must never be presented as an accurate Rec.709 conversion.
    // The recording texture is never modified.
    if (uniforms.showDisplayLUT > 0) {
        float3 linear;
        if (uniforms.curveType == 4) {
            // Inverse Sony S-Log3 transfer function.
            constexpr float log2_10 = 3.32192809489f;
            for (int i = 0; i < 3; ++i) {
                float p = finalColor[i];
                linear[i] = p >= (171.2102946929f / 1023.0f)
                    ? metal::exp2(((p * 1023.0f - 420.0f) / 261.5f) * log2_10) * 0.19f - 0.01f
                    : (p * 1023.0f - 95.0f) * 0.01125f / (171.2102946929f - 95.0f);
            }
        } else if (uniforms.curveType == 3) {
            // Inverse Apple Log 2 OETF.
            constexpr float r0 = -0.05641088f;
            constexpr float c = 47.28711236f;
            constexpr float beta = 0.00964052f;
            constexpr float invGamma = 1.0f / 0.08550479f;
            constexpr float delta = 0.69336945f;
            constexpr float breakpoint = c * (0.01f - r0) * (0.01f - r0);
            for (int i = 0; i < 3; ++i) {
                float p = finalColor[i];
                linear[i] = p < breakpoint
                    ? metal::sqrt(max(p, 0.0f) / c) + r0
                    : metal::exp2((p - delta) * invGamma) - beta;
            }
        } else {
            linear = finalColor;
        }
        // Linear BT.2020 (D65) -> linear BT.709 (D65), column-major.
        const float3x3 bt2020To709 = float3x3(
            float3( 1.660491f, -0.124550f, -0.018151f),
            float3(-0.587641f,  1.132900f, -0.100579f),
            float3(-0.072850f, -0.008349f,  1.118730f)
        );
        // Apple Log 2 uses Apple Wide Gamut, not BT.2020. This is the
        // Apple Wide Gamut (D65) -> BT.709 matrix derived from its published
        // RGB-to-XYZ primaries.
        const float3x3 appleWideGamutTo709 = float3x3(
            float3( 1.707280f, -0.125011f, -0.043624f),
            float3(-0.519020f,  1.314662f, -0.191214f),
            float3(-0.188261f, -0.189652f,  1.234839f)
        );
        // S-Gamut3.Cine D65 -> Rec.709 D65, from Sony's published xy primaries.
        const float3x3 sgamut3CineTo709 = float3x3(
            float3(1.626947410f, -0.178515527f, -0.044436115f),
            float3(-0.540138539f, 1.417940927f, -0.195919966f),
            float3(-0.086808871f, -0.239425400f, 1.240356081f)
        );
        float3 rgb709;
        if (uniforms.curveType == 4) {
            rgb709 = sgamut3CineTo709 * linear;
        } else if (uniforms.curveType == 3) {
            rgb709 = appleWideGamutTo709 * linear;
        } else if (uniforms.curveType == 0) {
            rgb709 = linear;
        } else {
            rgb709 = bt2020To709 * linear;
        }
        // Lens-shading compensation, white balance and the monitor transform
        // can clip Rec.709 whites before the underlying LOG signal clips.
        // Warn in this monitoring mode only; do not flag recoverable LOG
        // highlights just because their scene-linear reflectance exceeds 1.
        if (uniforms.showClipping > 0) {
            float displayPeak = max(rgb709.r, max(rgb709.g, rgb709.b));
            clipStrength = max(clipStrength, smoothstep(0.995f, 1.0f, displayPeak));
        }
        rgb709 = saturate(rgb709);

        // ITU-R BT.709 OETF (not the similar-but-different 2.2 display gamma).
        for (int i = 0; i < 3; ++i) {
            float v = rgb709[i];
            finalColor[i] = v < 0.018f ? 4.5f * v : 1.099f * metal::pow(v, 0.45f) - 0.099f;
        }
    }

    // ── Optional User 3D .cube Monitoring LUT ──
    // Runs on Log input when showDisplayLUT == 0, or on Rec.709 output when
    // showDisplayLUT > 0. The recorded video stream is never modified.
    if (uniforms.lutHasCustom > 0 && uniforms.lutSize >= 2 && uniforms.lutIntensity > 0.0f) {
        float3 dMin = uniforms.lutDomainMin.xyz;
        float3 dSpan = max(uniforms.lutDomainMax.xyz - dMin, float3(1e-5f));
        float3 normalized = saturate((finalColor - dMin) / dSpan);
        float n = float(uniforms.lutSize);
        float3 lutCoord = (normalized * (n - 1.0f) + 0.5f) / n;
        constexpr sampler lutSampler(coord::normalized, address::clamp_to_edge, filter::linear);
        float3 lutColor = lutTex.sample(lutSampler, lutCoord).rgb;
        finalColor = mix(finalColor, saturate(lutColor), saturate(uniforms.lutIntensity));
    }

    // Exposure aids measure the displayed signal (Log, Rec.709, or LUT). Sensor
    // clipping and encoded/display ceilings above remain independent warnings.
    if (uniforms.falseColor > 0 || (uniforms.showClipping > 0 && uniforms.zebraThreshold < 1.0f)) {
        float3 lumaWeights = (uniforms.showDisplayLUT > 0 || uniforms.lutHasCustom > 0 || uniforms.curveType == 0)
            ? float3(0.2126f, 0.7152f, 0.0722f) : float3(0.2627f, 0.6780f, 0.0593f);
        float luma = dot(saturate(finalColor), lumaWeights);
        if (uniforms.showClipping > 0 && uniforms.zebraThreshold < 1.0f) {
            float threshold = saturate(uniforms.zebraThreshold);
            clipStrength = max(clipStrength, smoothstep(max(0.0f, threshold - 0.005f),
                                                        threshold + 0.005f, luma));
        }
        if (uniforms.falseColor > 0) {
            // Discrete signal-level bands, matched by the viewfinder legend.
            if      (luma < 0.05f) finalColor = float3(0.38f, 0.10f, 0.65f);
            else if (luma < 0.15f) finalColor = float3(0.10f, 0.35f, 0.95f);
            else if (luma < 0.40f) finalColor = float3(luma);
            else if (luma < 0.50f) finalColor = float3(0.10f, 0.80f, 0.35f);
            else if (luma < 0.60f) finalColor = float3(0.95f, 0.42f, 0.70f);
            else if (luma < 0.80f) finalColor = float3(luma);
            else if (luma < 0.95f) finalColor = float3(1.0f, 0.85f, 0.08f);
            else                   finalColor = float3(1.0f, 0.12f, 0.12f);
        }
    }

    // ── Cinema Diagonal Zebra Stripes for Highlight Clipping ──
    float3 zebraColor = float3(1.0f, 0.15f, 0.15f);
    float zebraAlpha = 0.0f;
    if (uniforms.showClipping > 0 && clipStrength > 0.0f) {
        float stripe = step(0.5f, fract((in.position.x + in.position.y) / 14.0f));
        // A faint tint between stripes keeps narrow highlights visible even
        // when they happen to fall entirely in the gap of a stripe.
        zebraAlpha = mix(0.18f, 1.0f, stripe) * 0.85f * clipStrength;
    }

    // Focus peaking uses the source image before the display LUT.
    float3 peakColor = float3(0.0f, 1.0f, 0.25f);
    if (uniforms.peakingColor == 1) peakColor = float3(1.0f, 0.1f, 0.1f);
    else if (uniforms.peakingColor == 2) peakColor = float3(1.0f);
    else if (uniforms.peakingColor == 3) peakColor = float3(1.0f, 0.9f, 0.05f);
    float peakAlpha = 0.0f;
    if (uniforms.showFocusPeaking > 0) {
        // Widen the stencil slightly when downsampling so a sharp edge
        // between two display pixels still reaches the sharpness threshold.
        float2 source = float2(tex.get_width(), tex.get_height());
        float footprint = source.x / (float(uniforms.destSize.x) * magnification);
        float2 texel = (1.0f + 0.35f * saturate(footprint - 1.0f)) / source;
        constexpr float3 lumaW = float3(0.2627f, 0.6780f, 0.0593f);

        float tl = dot(tex.sample(s, uv + float2(-texel.x, -texel.y)).rgb, lumaW);
        float tc = dot(tex.sample(s, uv + float2( 0.0f,    -texel.y)).rgb, lumaW);
        float tr = dot(tex.sample(s, uv + float2( texel.x, -texel.y)).rgb, lumaW);
        float ml = dot(tex.sample(s, uv + float2(-texel.x,  0.0f)).rgb,    lumaW);
        float mr = dot(tex.sample(s, uv + float2( texel.x,  0.0f)).rgb,    lumaW);
        float bl = dot(tex.sample(s, uv + float2(-texel.x,  texel.y)).rgb, lumaW);
        float bc = dot(tex.sample(s, uv + float2( 0.0f,     texel.y)).rgb, lumaW);
        float br = dot(tex.sample(s, uv + float2( texel.x,  texel.y)).rgb, lumaW);

        float gx = (tr + 2.0f * mr + br) - (tl + 2.0f * ml + bl);
        float gy = (bl + 2.0f * bc + br) - (tl + 2.0f * tc + tr);
        float edgeMag = length(float2(gx, gy));

        // Divide out the Sobel weights. A floor in log code values keeps
        // noise in dark regions from being magnified into bright dots.
        float fine = edgeMag * 0.25f;
        float mean = (tc + bc + ml + mr) * 0.25f;
        float sensitivity = uniforms.peakingSensitivity == 0 ? 1.4f
                          : (uniforms.peakingSensitivity == 2 ? 0.72f : 1.0f);
        float threshold = (0.019f + 0.034f * mean) * sensitivity;
        if (fine > threshold) {
            // Follow the edge in both directions. A real contour should
            // keep the same light-to-dark direction on either side.
            float2 normal = float2(gx, gy) / edgeMag;
            float2 across = normal * texel * 2.5f;
            float2 along = float2(-normal.y, normal.x) * texel * 1.6f;
            float a = dot(tex.sample(s, uv + along + across).rgb -
                          tex.sample(s, uv + along - across).rgb, lumaW);
            float b = dot(tex.sample(s, uv - along + across).rgb -
                          tex.sample(s, uv - along - across).rgb, lumaW);
            float continuity = smoothstep(0.4f, 0.95f, min(a, b) / threshold);
            // A broad, defocused transition has much less contrast over
            // the inner samples than over the outer ones. Suppress it even if it is bright.
            float wide = max(0.5f * (a + b), threshold);
            float sharpness = smoothstep(0.50f, 0.80f, fine / wide);
            float contrast = smoothstep(threshold, threshold * 1.6f, fine);
            // Both outer samples can land on the background of a fine line.
            // Look for matching contrast in the two adjacent rows or columns
            // of the Sobel stencil. Isolated dots lack this local support.
            float support = abs(gx) >= abs(gy)
                ? min((tr - tl) * normal.x, (br - bl) * normal.x)
                : min((bl - tl) * normal.y, (br - tr) * normal.y);
            float line = smoothstep(0.75f, 1.5f, support / threshold)
                       * (1.0f - smoothstep(0.3f, 0.8f, wide / fine));
            peakAlpha = contrast * max(0.85f * continuity * sharpness, 0.65f * line);
        }
    }

    // If rendering ONLY HUD overlay graphics over the stock hardware camera preview:
    if (uniforms.overlayOnly > 0) {
        float3 overlayRGB = float3(0.0f);
        float overlayAlpha = 0.0f;

        if (zebraAlpha > 0.0f) {
            overlayRGB = zebraColor * zebraAlpha;
            overlayAlpha = zebraAlpha;
        }
        if (peakAlpha > 0.0f) {
            overlayRGB = mix(overlayRGB, peakColor * peakAlpha, peakAlpha);
            overlayAlpha = max(overlayAlpha, peakAlpha);
        }
        return float4(overlayRGB, overlayAlpha);
    }

    // Standard Viewfinder Display: composite zebra stripes & neon green peaking over finalColor
    if (zebraAlpha > 0.0f) {
        finalColor = mix(finalColor, zebraColor, zebraAlpha);
    }
    if (peakAlpha > 0.0f) {
        finalColor = mix(finalColor, peakColor, peakAlpha);
    }

    return float4(finalColor, 1.0f);
}


// ──────────────────────────────────────────────────────────────────────
// AREA-INTEGRATING ANTI-ALIASED CROP AND RESAMPLE
//
// Clean 4-tap footprint integration using hardware bilinear filtering.
// Eliminates:
//   1. Negative-lobe ringing & moiré patterns (the "dotted overlay")
//   2. Optical axis phase interference (the "colorless shape in centre")
//   3. False color fringing and haloing on high-contrast edges
// ──────────────────────────────────────────────────────────────────────
struct CropParams {
    float scaleX;
    float scaleY;
    float startX;
    float startY;
    int   flip180;
    int   preserveClipping;
    int   rawBinScale;
    float blackLevel;
    float whiteLevel;
};

static inline float4 sampleCrop(
    texture2d<float, access::sample> src, constant CropParams &crop, uint2 size, uint2 gid)
{
    constexpr sampler s(coord::pixel, address::clamp_to_edge, filter::linear);

    float effectiveX = crop.flip180 ? float(size.x - 1 - gid.x) : float(gid.x);
    float effectiveY = crop.flip180 ? float(size.y - 1 - gid.y) : float(gid.y);

    float srcX = metal::fma(effectiveX, crop.scaleX, crop.startX);
    float srcY = metal::fma(effectiveY, crop.scaleY, crop.startY);

    // Common case: recording Open Gate after 2x CFA binning. At texel
    // centers the bilinear RGB sample and the clipping footprint both
    // resolve to the same single source texel. Avoid both the sampler
    // and the dynamic clipping scan without changing their result.
    if (crop.scaleX == 1.0f && crop.scaleY == 1.0f &&
        fract(crop.startX) == 0.5f && fract(crop.startY) == 0.5f) {
        int2 last = int2(src.get_width(), src.get_height()) - 1;
        float4 direct = src.read(uint2(clamp(int2(floor(float2(srcX, srcY))), int2(0), last)));
        direct.a = saturate(direct.a);
        return direct;
    }

    float4 result;
    // An aligned 2:1 reduction is an exact 2x2 box average with one bilinear tap.
    bool alignedBox = crop.scaleX == 2.0f && crop.scaleY == 2.0f &&
                      fract(crop.startX) == 0.0f && fract(crop.startY) == 0.0f;
    if (!alignedBox && (crop.scaleX > 1.05f || crop.scaleY > 1.05f)) {
        // Anti-aliased area integration over 4 quadrants with positive weights (+0.25 each):
        // Each bilinear tap averages a 2x2 texel block; 4 symmetrically spaced taps cover
        // the entire footprint smoothly without negative lobes or checkerboard moiré.
        float offX = 0.25f * crop.scaleX;
        float offY = 0.25f * crop.scaleY;
        float4 s00 = src.sample(s, float2(srcX - offX, srcY - offY));
        float4 s10 = src.sample(s, float2(srcX + offX, srcY - offY));
        float4 s01 = src.sample(s, float2(srcX - offX, srcY + offY));
        float4 s11 = src.sample(s, float2(srcX + offX, srcY + offY));
        result = 0.25f * (s00 + s10 + s01 + s11);
    } else {
        // 1:1 sensor-crop or zoom: single phase-correct hardware-filtered sample
        result = src.sample(s, float2(srcX, srcY));
    }

    result.a = saturate(result.a);
    if (crop.preserveClipping != 0 && result.a > 0.0f) {
        result.a = min(result.a, minimumClippingAlpha(src, float2(srcX, srcY),
                                                     float2(crop.scaleX, crop.scaleY)));
    }
    return result;
}

kernel void sampleScopePixels(
    texture2d<float, access::read> src [[texture(0)]],
    texture2d<float, access::write> dst [[texture(1)]],
    uint2 gid [[thread_position_in_grid]])
{
    uint2 size(dst.get_width(), dst.get_height());
    if (any(gid >= size)) return;
    uint2 sourceSize(src.get_width(), src.get_height());
    uint2 lo = gid * sourceSize / size;
    uint2 hi = (gid + 1u) * sourceSize / size;
    uint2 span = max(hi - lo, uint2(1u));
    // Stable hash per cell avoids a fixed sampling phase on periodic patterns.
    uint seed = gid.x * 0x9e3779b9u ^ gid.y * 0x85ebca6bu;
    seed ^= seed >> 16u;
    seed *= 0x7feb352du;
    seed ^= seed >> 15u;
    seed *= 0x846ca68bu;
    seed ^= seed >> 16u;
    uint2 offset = uint2(seed & 0xffffu, seed >> 16u) % span;
    dst.write(src.read(min(lo + offset, sourceSize - 1u)), gid);
}

kernel void cropAndEncodeLog(
    texture2d<float, access::sample> src [[texture(0)]],
    texture2d<float, access::write> dst [[texture(1)]],
    texture2d<float, access::read> fullRaw [[texture(2)]],
    constant CropParams &crop [[buffer(0)]],
    constant int &curveType [[buffer(1)]],
    uint2 gid [[thread_position_in_grid]])
{
    uint2 size(dst.get_width(), dst.get_height());
    if (any(gid >= size)) return;
    // Match the previous RGBA16Float crop intermediate's rounding in registers.
    float4 linear = float4(half4(sampleCrop(src, crop, size, gid)));
    // If the RGB path bins Bayer samples, averaging can conceal a saturated
    // sensel. Read the corresponding unbinned footprint for monitoring only.
    if (crop.preserveClipping != 0 && crop.rawBinScale > 1 && linear.a > 0.0f) {
        float2 p = crop.flip180 ? float2(size - 1u - gid) : float2(gid);
        float2 scale = float2(crop.scaleX, crop.scaleY) * float(crop.rawBinScale);
        float2 center = p * scale + float2(crop.startX, crop.startY) * float(crop.rawBinScale);
        int2 last = int2(fullRaw.get_width(), fullRaw.get_height()) - 1;
        int2 lo = clamp(int2(floor(center - 0.5f * scale)), int2(0), last);
        int2 hi = clamp(int2(ceil(center + 0.5f * scale)) - 1, lo, last);
        float peak = crop.blackLevel;
        // Exactly aligned 2x2 footprint (the normal binned Open Gate
        // recording path). Four explicit reads avoid two dynamic loops.
        if (all(hi - lo == int2(1))) {
            peak = max(max(fullRaw.read(uint2(lo)).r, fullRaw.read(uint2(hi)).r),
                       max(fullRaw.read(uint2(hi.x, lo.y)).r, fullRaw.read(uint2(lo.x, hi.y)).r));
        } else {
            for (int y = lo.y; y <= hi.y; ++y) {
                for (int x = lo.x; x <= hi.x; ++x) {
                    peak = max(peak, fullRaw.read(uint2(x, y)).r);
                }
            }
        }
        float rawPeak = saturate((peak - crop.blackLevel) / max(crop.whiteLevel - crop.blackLevel, 1e-6f));
        linear.a = min(linear.a, 1.0f - smoothstep(0.975f, 0.995f, rawPeak));
    }
    dst.write(float4(encodeLogCurve(linear.rgb, curveType), linear.a), gid);
}

// Experimental recording fusion. The production kernels above remain independent.
static inline half4 cropLogForPackingExperiment(
    texture2d<float, access::sample> src,
    texture2d<float, access::read> fullRaw,
    constant CropParams &crop, int curveType, uint2 size, uint2 gid)
{
    // Match the previous RGBA16Float crop intermediate's rounding in registers.
    float4 linear = float4(half4(sampleCrop(src, crop, size, gid)));
    // If the RGB path bins Bayer samples, averaging can conceal a saturated
    // sensel. Read the corresponding unbinned footprint for monitoring only.
    if (crop.preserveClipping != 0 && crop.rawBinScale > 1 && linear.a > 0.0f) {
        float2 p = crop.flip180 ? float2(size - 1u - gid) : float2(gid);
        float2 scale = float2(crop.scaleX, crop.scaleY) * float(crop.rawBinScale);
        float2 center = p * scale + float2(crop.startX, crop.startY) * float(crop.rawBinScale);
        int2 last = int2(fullRaw.get_width(), fullRaw.get_height()) - 1;
        int2 lo = clamp(int2(floor(center - 0.5f * scale)), int2(0), last);
        int2 hi = clamp(int2(ceil(center + 0.5f * scale)) - 1, lo, last);
        float peak = crop.blackLevel;
        // Exactly aligned 2x2 footprint (the normal binned Open Gate
        // recording path). Four explicit reads avoid two dynamic loops.
        if (all(hi - lo == int2(1))) {
            peak = max(max(fullRaw.read(uint2(lo)).r, fullRaw.read(uint2(hi)).r),
                       max(fullRaw.read(uint2(hi.x, lo.y)).r, fullRaw.read(uint2(lo.x, hi.y)).r));
        } else {
            for (int y = lo.y; y <= hi.y; ++y) {
                for (int x = lo.x; x <= hi.x; ++x) {
                    peak = max(peak, fullRaw.read(uint2(x, y)).r);
                }
            }
        }
        float rawPeak = saturate((peak - crop.blackLevel) / max(crop.whiteLevel - crop.blackLevel, 1e-6f));
        linear.a = min(linear.a, 1.0f - smoothstep(0.975f, 0.995f, rawPeak));
    }
    // Preserve the LOG texture's RGBA16Float write/read boundary before packing.
#ifdef OWLENS_MAC_TEXTURE_RTZ
    float4 encoded = float4(encodeLogCurve(linear.rgb, curveType), linear.a);
    // Offline experiment only. Match truncating half-float texture writes.
    half4 rounded = half4(encoded);
    ushort4 bits = as_type<ushort4>(rounded);
    return as_type<half4>(select(bits, bits - ushort4(1), abs(float4(rounded)) > abs(encoded)));
#else
    return half4(float4(encodeLogCurve(linear.rgb, curveType), linear.a));
#endif
}

kernel void cropAndPack420Experiment(
    texture2d<float, access::sample> src [[texture(0)]],
    texture2d<float, access::write> logDst [[texture(1)]],
    texture2d<float, access::read> fullRaw [[texture(2)]],
    texture2d<float, access::write> dstY [[texture(3)]],
    texture2d<float, access::write> dstUV [[texture(4)]],
    constant CropParams &crop [[buffer(0)]],
    constant int &curveType [[buffer(1)]],
    uint2 gid [[thread_position_in_grid]])
{
    uint2 uvSize(dstUV.get_width(), dstUV.get_height());
    if (any(gid >= uvSize)) return;
    uint2 size(dstY.get_width(), dstY.get_height());
    uint baseX = gid.x * 2u;
    uint baseY = gid.y * 2u;
    // Swift selects this kernel only for exact even-size plane layouts.
    if (baseX + 1u >= size.x || baseY + 1u >= size.y) return;
    uint2 p00Coord(baseX, baseY);
    uint2 p10Coord(baseX + 1u, baseY);
    uint2 p01Coord(baseX, baseY + 1u);
    uint2 p11Coord(baseX + 1u, baseY + 1u);
    half4 l00 = cropLogForPackingExperiment(src, fullRaw, crop, curveType, size, p00Coord);
    half4 l10 = cropLogForPackingExperiment(src, fullRaw, crop, curveType, size, p10Coord);
    half4 l01 = cropLogForPackingExperiment(src, fullRaw, crop, curveType, size, p01Coord);
    half4 l11 = cropLogForPackingExperiment(src, fullRaw, crop, curveType, size, p11Coord);
    if (logDst.get_width() == uvSize.x && logDst.get_height() * 2u == size.y) {
        float3 rgb = (float3(l00.rgb) + float3(l10.rgb) + float3(l01.rgb) + float3(l11.rgb)) * 0.25f;
        logDst.write(float4(rgb, min(min(l00.a, l10.a), min(l01.a, l11.a))), gid);
    } else {
        logDst.write(float4(l00), p00Coord);
        logDst.write(float4(l10), p10Coord);
        logDst.write(float4(l01), p01Coord);
        logDst.write(float4(l11), p11Coord);
    }
    float3 p00 = float3(l00.rgb);
    float3 p10 = float3(l10.rgb);
    float3 p01 = float3(l01.rgb);
    float3 p11 = float3(l11.rgb);

    // BT.2020 NCL Y'CbCr transport for every log RGB gamut. The
    // coefficients describe packing, not the scene RGB primaries.
    constexpr float3 wY = float3(0.2627f, 0.6780f, 0.0593f);
    // Spell out the FP32 accumulation order rather than let the larger
    // fused kernel choose a different lowering of dot under fast math.
    // The failing A14 Apple Log 2 block has identical stored LOG words;
    // FP32 emulation reproduces its Cr tie with a one-ULP luma change.
    float y00 = metal::fma(p00.b, wY.b, metal::fma(p00.g, wY.g, p00.r * wY.r));
    float y10 = metal::fma(p10.b, wY.b, metal::fma(p10.g, wY.g, p10.r * wY.r));
    float y01 = metal::fma(p01.b, wY.b, metal::fma(p01.g, wY.g, p01.r * wY.r));
    float y11 = metal::fma(p11.b, wY.b, metal::fma(p11.g, wY.g, p11.r * wY.r));

    // 10-bit Video Range quantization (SMPTE / ITU standard):
    // Y: 64 to 940 (range = 876) -> [64..940] / 65535 * 64
    // Cb, Cr: 64 to 960 (range = 896, center = 512) -> [64..960] / 65535 * 64
    constexpr float kScaleY = 876.0f;
    constexpr float kOffsetY = 64.0f;
    constexpr float kScaleC = 896.0f;
    constexpr float kOffsetC = 512.0f;
    constexpr float kInvChromaB = 1.0f / 1.8814f;
    constexpr float kInvChromaR = 1.0f / 1.4746f;

    float normY00 = pack10VideoRange(metal::fma(saturate(y00), kScaleY, kOffsetY));
    float normY10 = pack10VideoRange(metal::fma(saturate(y10), kScaleY, kOffsetY));
    float normY01 = pack10VideoRange(metal::fma(saturate(y01), kScaleY, kOffsetY));
    float normY11 = pack10VideoRange(metal::fma(saturate(y11), kScaleY, kOffsetY));

    uint dstYW = dstY.get_width();
    uint dstYH = dstY.get_height();
    if (baseX + 1u < dstYW && baseY + 1u < dstYH) {
        dstY.write(float4(normY00, 0.0f, 0.0f, 1.0f), uint2(baseX, baseY));
        dstY.write(float4(normY10, 0.0f, 0.0f, 1.0f), uint2(baseX + 1u, baseY));
        dstY.write(float4(normY01, 0.0f, 0.0f, 1.0f), uint2(baseX, baseY + 1u));
        dstY.write(float4(normY11, 0.0f, 0.0f, 1.0f), uint2(baseX + 1u, baseY + 1u));
    } else {
        if (baseX < dstYW && baseY < dstYH) {
            dstY.write(float4(normY00, 0.0f, 0.0f, 1.0f), uint2(baseX, baseY));
        }
        if (baseX + 1u < dstYW && baseY < dstYH) {
            dstY.write(float4(normY10, 0.0f, 0.0f, 1.0f), uint2(baseX + 1u, baseY));
        }
        if (baseX < dstYW && baseY + 1u < dstYH) {
            dstY.write(float4(normY01, 0.0f, 0.0f, 1.0f), uint2(baseX, baseY + 1u));
        }
        if (baseX + 1u < dstYW && baseY + 1u < dstYH) {
            dstY.write(float4(normY11, 0.0f, 0.0f, 1.0f), uint2(baseX + 1u, baseY + 1u));
        }
    }

    // Full-height chroma preserves independent colour on both rows.
    if (uvSize.y == size.y) {
        for (uint row = 0; row < 2; ++row) {
            float3 rgb = 0.5f * (row == 0 ? p00 + p10 : p01 + p11);
            float luma = 0.5f * (row == 0 ? y00 + y10 : y01 + y11);
            float cb = clamp((rgb.b - luma) * kInvChromaB, -0.5f, 0.5f);
            float cr = clamp((rgb.r - luma) * kInvChromaR, -0.5f, 0.5f);
            dstUV.write(float4(pack10VideoRange(metal::fma(cb, kScaleC, kOffsetC)),
                               pack10VideoRange(metal::fma(cr, kScaleC, kOffsetC)), 0, 1),
                        uint2(gid.x, baseY + row));
        }
        return;
    }

    // ITU-R BT.2020 / HEVC Type 0 horizontally left-cosited chroma sampling:
    // Aligns chroma phase with the left luma column (x = 0, y = 0.5) to eliminate
    // 0.5-pixel color fringing on high-contrast vertical transitions.
    // Keep the left-column multiply fused with the weighted right column.
    // Reversing this contraction or splitting it into two rounded products
    // moves the diagnosed Cr input from 519.49993896484375 to 519.5.
    float3 avgRGB = metal::fma(float3(0.375f), p00 + p01, 0.125f * (p10 + p11));
    float avgY = metal::fma(0.375f, y00 + y01, 0.125f * (y10 + y11));
    float cb = (avgRGB.b - avgY) * kInvChromaB;
    float cr = (avgRGB.r - avgY) * kInvChromaR;

    // Preserve log shadow chroma, including values below the black pedestal.
    // Noise reduction belongs upstream; gating here discards signed log colour.

    float normCb = pack10VideoRange(metal::fma(clamp(cb, -0.5f, 0.5f), kScaleC, kOffsetC));
    float normCr = pack10VideoRange(metal::fma(clamp(cr, -0.5f, 0.5f), kScaleC, kOffsetC));

    dstUV.write(float4(normCb, normCr, 0.0f, 1.0f), gid);
}


// Experiment: exact aligned 2:1 reduction of an unbinned scene. Keep the
// baseline hardware bilinear sample and half-float boundary, but specialize
// the fixed footprint. Swift admits only full-frame 2:1 geometry.
kernel void cropAndEncodeLogAligned2xExperiment(
    texture2d<float, access::sample> src [[texture(0)]],
    texture2d<float, access::write> dst [[texture(1)]],
    texture2d<float, access::read> fullRaw [[texture(2)]],
    constant CropParams &crop [[buffer(0)]],
    constant int &curveType [[buffer(1)]],
    uint2 gid [[thread_position_in_grid]])
{
    uint2 size(dst.get_width(), dst.get_height());
    if (any(gid >= size)) return;
    constexpr sampler s(coord::pixel, address::clamp_to_edge, filter::linear);
    uint2 p = crop.flip180 ? size - 1u - gid : gid;
    uint2 lo = p * 2u;
    float4 result = src.sample(s, float2(lo + 1u));
    result.a = saturate(result.a);
    if (crop.preserveClipping != 0 && result.a > 0.0f) {
        float a = min(min(src.read(lo).a, src.read(lo + uint2(1,0)).a),
                      min(src.read(lo + uint2(0,1)).a, src.read(lo + uint2(1,1)).a));
        result.a = min(result.a, saturate(a));
    }
    float4 linear = float4(half4(result));
    dst.write(float4(encodeLogCurve(linear.rgb, curveType), linear.a), gid);
}
