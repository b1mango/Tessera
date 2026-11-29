// Compiled at runtime with MTLDevice.makeLibrary(source:options:).
#include <metal_stdlib>
using namespace metal;

// Must match TsRect in core/include/tessera_core.h byte for byte.
struct TsRect {
    float x;
    float y;
    float w;
    float h;
    uint node;
    ushort depth;
    uchar color;
    uchar flags;
};
static_assert(sizeof(TsRect) == 24, "TsRect must be 24 bytes");

// Must match Renderer.Uniforms.
struct Uniforms {
    float2 viewport;  // canvas size in points
    float scale;      // device pixels per point
    float reserved;
};

constant uint kFlagDir = 1u << 0;
constant uint kFlagCleanable = 1u << 1;

constant float3 kCanvas = float3(0.102, 0.110, 0.122);

// Low-saturation hues with roughly even lightness.
constant float3 kPalette[10] = {
    float3(0.384, 0.522, 0.678),  // steel blue
    float3(0.333, 0.580, 0.565),  // teal
    float3(0.451, 0.588, 0.443),  // sage
    float3(0.588, 0.565, 0.380),  // olive
    float3(0.663, 0.537, 0.369),  // ochre
    float3(0.675, 0.463, 0.408),  // clay
    float3(0.659, 0.447, 0.537),  // rose
    float3(0.553, 0.475, 0.667),  // mauve
    float3(0.443, 0.494, 0.698),  // indigo
    float3(0.478, 0.533, 0.584),  // slate
};

struct VertexOut {
    float4 position [[position]];
    float2 local;                // point offset inside the rectangle
    float2 size [[flat]];
    uint color [[flat]];
    uint flags [[flat]];
    uint depth [[flat]];
};

vertex VertexOut treemap_vertex(uint vid [[vertex_id]],
                                uint iid [[instance_id]],
                                const device TsRect *rects [[buffer(0)]],
                                constant Uniforms &u [[buffer(1)]]) {
    TsRect r = rects[iid];
    // Triangle strip corners: (0,0) (1,0) (0,1) (1,1).
    float2 corner = float2(float(vid & 1u), float(vid >> 1));
    float2 size = float2(r.w, r.h);
    float2 point = float2(r.x, r.y) + corner * size;

    // Top-left origin in points to Metal NDC.
    float2 ndc = float2(point.x / u.viewport.x * 2.0 - 1.0,
                        1.0 - point.y / u.viewport.y * 2.0);

    VertexOut out;
    out.position = float4(ndc, 0.0, 1.0);
    out.local = corner * size;
    out.size = size;
    out.color = r.color;
    out.flags = r.flags;
    out.depth = r.depth;
    return out;
}

static float rounded_box(float2 p, float2 half_size, float radius) {
    float2 q = abs(p) - half_size + radius;
    return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - radius;
}

fragment float4 treemap_fragment(VertexOut in [[stage_in]],
                                 constant Uniforms &u [[buffer(0)]]) {
    bool is_dir = (in.flags & kFlagDir) != 0;
    bool is_root = in.depth == 0;
    float px = 1.0 / max(u.scale, 1.0);  // one device pixel in points

    float inset = is_root ? 0.0 : (is_dir ? 0.5 : 0.75);
    float2 half_size = max(in.size * 0.5 - inset, float2(0.0));
    float radius = is_root ? 0.0 : min(is_dir ? 4.0 : 3.0, min(half_size.x, half_size.y));
    float d = rounded_box(in.local - in.size * 0.5, half_size, radius);
    float coverage = clamp(0.5 - d / px, 0.0, 1.0);
    if (coverage <= 0.0) {
        discard_fragment();
    }

    float3 base = kPalette[in.color % 10u];
    float3 rgb;
    if (is_root) {
        rgb = mix(kCanvas, float3(1.0), 0.015);
    } else if (is_dir) {
        float3 fill = mix(kCanvas, base, 0.18);
        float3 border = mix(kCanvas, base, 0.50);
        float border_width = max(px, 0.5);
        float edge = clamp((d + border_width) / px + 0.5, 0.0, 1.0);
        rgb = mix(fill, border, edge);
    } else {
        rgb = base;
    }

    if ((in.flags & kFlagCleanable) != 0) {
        // 45-degree stripes in device pixels, anti-aliased over one pixel.
        float period = 7.0 * u.scale;
        float s = (in.position.x + in.position.y) * 0.70710678;
        float distance_to_center = abs(fract(s / period) - 0.5) * period;
        float stripe = clamp(period * 0.2 - distance_to_center + 0.5, 0.0, 1.0);
        rgb = mix(rgb, float3(1.0), 0.16 * stripe);
    }

    return float4(rgb, coverage);
}
