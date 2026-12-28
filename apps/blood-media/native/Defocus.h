// Mask-aware blur on the original NV12 planes. The two sampling rings and
// foreground rejection follow media.filter's portrait compositor. Keeping
// chroma subsampled changes rounding and avoids the RGBA staging frame.
static NSString *const defocusSource = @"#include <metal_stdlib>\n" BM_SOURCE(
    using namespace metal;

    constant int2 taps[16] = {
        {-2,0}, {2,0}, {0,-2}, {0,2}, {-1,-1}, {1,-1}, {1,1}, {-1,1},
        {-4,0}, {4,0}, {0,-4}, {0,4}, {-3,-3}, {3,-3}, {3,3}, {-3,3}
    };

    float near_weight(texture2d<float, access::read> mask, uint2 p, uint2 size, bool chroma) {
        uint2 dims(mask.get_width(), mask.get_height());
        if (!chroma) return mask.read(p * dims / size).r;
        // Never borrow a chroma pair that straddles the subject contour.
        uint2 a = (2 * p) * dims / size;
        uint2 b = (2 * p + 1) * dims / size;
        float va = max(mask.read(a).r, mask.read(b).r);
        float vb = max(mask.read(uint2(a.x, b.y)).r, mask.read(uint2(b.x, a.y)).r);
        return max(va, vb);
    }

    float4 blur_plane(texture2d<float, access::read> plane, texture2d<float, access::read> mask,
                      uint2 p, uint2 size, int radius, bool chroma) {
        float4 original = plane.read(p);
        float focus = near_weight(mask, p, size, chroma);
        if (focus == 1.0f) return original;
        float footprint = float(radius) * (1 - focus) / (chroma ? 8.0f : 4.0f);
        float4 sum = 0;
        float total = 0;
        int2 last = int2(plane.get_width(), plane.get_height()) - 1;
        for (uint i = 0; i < 16; i++) {
            int2 delta = int2(round(float2(taps[i]) * footprint));
            uint2 pt = uint2(clamp(int2(p) + delta, int2(0), last));
            float w = 1.0f - near_weight(mask, pt, size, chroma);
            sum += w * plane.read(pt);
            total += w;
        }
        return total > 0.0f ? mix(sum / total, original, focus) : original;
    }

    kernel void live_defocus(texture2d<float, access::read> y [[texture(0)]],
                             texture2d<float, access::read> uv [[texture(1)]],
                             texture2d<float, access::write> outY [[texture(2)]],
                             texture2d<float, access::write> outUV [[texture(3)]],
                             texture2d<float, access::read> mask [[texture(4)]],
                             constant int *cfg [[buffer(0)]], uint2 q [[thread_position_in_grid]]) {
        if (q.x >= uv.get_width() || q.y >= uv.get_height()) return;
        uint2 size(y.get_width(), y.get_height());
        for (uint j = 0; j < 4; ++j) {
            uint2 p = 2 * q + uint2(j & 1, j >> 1);
            outY.write(blur_plane(y, mask, p, size, cfg[0], false), p);
        }
        outUV.write(blur_plane(uv, mask, q, size, cfg[0], true), q);
    }
);
