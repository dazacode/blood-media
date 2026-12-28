// Positive barycentric weights select a diagonal using the local gradient.
// Clamp after quantization so even a rounding tie cannot introduce overshoot.
static NSString *const edgeSource = @"#include <metal_stdlib>\n" BM_SOURCE(
    using namespace metal;
    float2 enlarge(texture2d<float, access::read> plane, uint2 outSize, uint2 xy) {
        uint2 dims(plane.get_width(), plane.get_height());
        uint2 step = outSize * 2;
        uint2 num = max((2 * xy + 1) * dims, outSize) - outSize;
        uint2 start = num / step, end = min(start + 1, dims - 1);
        float2 f = float2(num % step) / float2(step);
        float2 a = round(plane.read(start).rg * 255.0f);
        float2 b = round(plane.read(uint2(end.x,start.y)).rg * 255.0f);
        float2 c = round(plane.read(uint2(start.x,end.y)).rg * 255.0f);
        float2 d = round(plane.read(end).rg * 255.0f);
        float2 ad = abs(a - d), bc = abs(b - c);
        float2 bilinear = mix(mix(a,b,f.x), mix(c,d,f.x), f.y);
        float2 left = f.x > f.y ? a*(1-f.x) + b*(f.x-f.y) + d*f.y : a*(1-f.y) + c*(f.y-f.x) + d*f.x;
        float2 right = f.x + f.y < 1 ? a*(1-f.x-f.y) + b*f.x + c*f.y
                                      : d*(f.x+f.y-1) + b*(1-f.y) + c*(1-f.x);
        float2 v = select(select(right, left, ad < bc), bilinear, ad == bc);
        return clamp(floor(v + 0.5f), min(min(a,b),min(c,d)), max(max(a,b),max(c,d))) / 255.0f;
    }

    kernel void live_scale(texture2d<float, access::read> y [[texture(0)]],
                           texture2d<float, access::read> uv [[texture(1)]],
                           texture2d<float, access::write> outY [[texture(2)]],
                           texture2d<float, access::write> outUV [[texture(3)]],
                           uint2 xy [[thread_position_in_grid]]) {
        uint2 dst(outY.get_width(), outY.get_height());
        if (any(xy >= dst)) return;
        outY.write(float4(enlarge(y, dst, xy),0,0), xy);
        if (all(xy < dst/2)) outUV.write(float4(enlarge(uv, dst/2, xy),0,0), xy);
    }
);

// Expand SDR using the Blood autohdr highlight curve. Keep intermediate
// linear light in half precision, with float for the transfer functions and
// final 10-bit code quantization. One invocation owns each 2×2 chroma cell.
static NSString *const hdrSource = @"#include <metal_stdlib>\n" BM_SOURCE(
    using namespace metal;

    float3 expand(float y, float2 c, float peak, float white, float gamma) {
        float3 rgb = saturate(float3(y + 1.5748f * c.y, y - 0.187324f * c.x - 0.468124f * c.y,
                                     y + 1.8556f * c.x));
        float3 linear = select(pow((rgb + 0.099f) / 1.099f, float3(1.0f/0.45f)), rgb / 4.5f, rgb < 0.081f);
        const float3x3 to2020 = float3x3(
            float3(0.627404f, 0.069097f, 0.016391f),
            float3(0.329283f, 0.919540f, 0.088013f),
            float3(0.043313f, 0.011362f, 0.895595f));
        half3 wide = half3(saturate(to2020 * linear));
        float3 weights(0.2627f,0.6780f,0.0593f);
        float light = dot(float3(wide),weights);
        float t = max(0.0f, light - 0.75f) * 4.0f;
        float gain = light > 0.75f ? (white + (peak-white) * t*t) / light : white / 0.75f;
        float3 nits = float3(half3(min(peak,float3(wide) * gain)));
        float3 signal;
        if (gamma != 0) {
            float3 scaled = nits / peak;
            float luminance = dot(scaled, weights);
            float3 scene = luminance == 0 ? float3(0) : scaled * pow(luminance, (1-gamma)/gamma);
            signal = select(0.17883277f * log(max(float3(1e-6f), 12*scene - 0.28466892f)) + 0.55991073f,
                            sqrt(3*scene), scene <= 1.0f/12.0f);
        } else {
            float3 lightPQ = pow(nits * 0.0001f, float3(2610.0f / 16384.0f));
            signal = pow((0.8359375f + 18.8515625f * lightPQ) / (1.0f + 18.6875f * lightPQ),
                         float3(2523.0f / 32.0f));
        }
        float yy = dot(signal, weights);
        return float3(yy, (signal.b - yy) / 1.8814f, (signal.r - yy) / 1.4746f);
    }

    kernel void live_hdr(texture2d<float, access::read> y [[texture(0)]],
                         texture2d<float, access::read> uv [[texture(1)]],
                         texture2d<float, access::write> outY [[texture(2)]],
                         texture2d<float, access::write> outUV [[texture(3)]],
                         constant int *config [[buffer(0)]],
                         uint2 xy [[thread_position_in_grid]]) {
        if (xy.x >= uv.get_width() || xy.y >= uv.get_height()) return;
        float peak = float(config[0]);
        float gamma = config[2] ? 1.2f * pow(1.111f,log2(peak/1000.0f)) : 0;
        float2 c = (round(uv.read(xy).rg * 255.0f) - 128) / 224;
        float2 chroma = float2(0);
        for (uint j = 0; j < 4; ++j) {
            uint2 at = xy * 2 + uint2(j & 1, j >> 1);
            float luma = saturate((round(y.read(at).r * 255.0f) - 16) / 219);
            float3 rgb = expand(luma, c, peak, float(config[1]), gamma);
            float value = clamp(round(64 + rgb.x * 876), 64.0f, 940.0f);
            outY.write(float4(value * (64.0f/65535.0f)), at);
            chroma += rgb.yz;
        }
        float2 codes = clamp(round(512 + chroma * 224),64.0f,960.0f);
        outUV.write(float4(codes * (64.0f/65535.0f),0,0),xy);
    }
);
