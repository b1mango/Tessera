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

// Must match Renderer.Uniforms (32 bytes, no implicit padding).
// Camera: screen point = layout point * zoom + pan (all in points).
struct Uniforms {
    float2 viewport;   // canvas size in points
    float scale;       // device pixels per point
    float zoom;        // camera zoom, 1 = identity
    float2 pan;        // camera translation in screen points
    uint hoveredNode;  // TsRect.node under the pointer, 0xFFFFFFFF = none
    uint reserved;
};
static_assert(sizeof(Uniforms) == 32, "Uniforms must be 32 bytes");
static_assert(alignof(Uniforms) == 8, "Uniforms must be 8-byte aligned");
static_assert(__builtin_offsetof(Uniforms, viewport) == 0, "Uniforms.viewport offset");
static_assert(__builtin_offsetof(Uniforms, scale) == 8, "Uniforms.scale offset");
static_assert(__builtin_offsetof(Uniforms, zoom) == 12, "Uniforms.zoom offset");
static_assert(__builtin_offsetof(Uniforms, pan) == 16, "Uniforms.pan offset");
static_assert(__builtin_offsetof(Uniforms, hoveredNode) == 24, "Uniforms.hoveredNode offset");
static_assert(__builtin_offsetof(Uniforms, reserved) == 28, "Uniforms.reserved offset");

// Must match Renderer.Theme (48 bytes). canvas.w is 1 for the dark theme.
struct Theme {
    float4 canvas;
    float4 accent;
    uint selectedNode;  // TsRect.node with the selection ring, 0xFFFFFFFF = none
    uint options;
    float2 reserved;
};
static_assert(sizeof(Theme) == 48, "Theme must be 48 bytes");
static_assert(__builtin_offsetof(Theme, selectedNode) == 32, "Theme.selectedNode offset");

constant uint kFlagDir = 1u << 0;
constant uint kFlagCleanable = 1u << 1;
constant uint kFlagSelected = 1u << 2;
constant uint kFlagAggregate = 1u << 3;
constant uint kFlagNoPermission = 1u << 4;
constant uint kFlagDataless = 1u << 5;
constant uint kFlagMatch = 1u << 6;   // Swift-side: matches the search
constant uint kFlagDimmed = 1u << 7;  // Swift-side: dimmed by the search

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
    float2 local;                // screen-point offset inside the rectangle
    float2 size [[flat]];        // on-screen size in points
    uint color [[flat]];
    uint flags [[flat]];
    uint depth [[flat]];
    uint node [[flat]];
};

vertex VertexOut treemap_vertex(uint vid [[vertex_id]],
                                uint iid [[instance_id]],
                                const device TsRect *rects [[buffer(0)]],
                                constant Uniforms &u [[buffer(1)]]) {
    TsRect r = rects[iid];
    // Triangle strip corners: (0,0) (1,0) (0,1) (1,1).
    float2 corner = float2(float(vid & 1u), float(vid >> 1));
    // Zooming and panning only move the camera; the layout is never redone.
    float2 origin = float2(r.x, r.y) * u.zoom + u.pan;
    float2 size = float2(r.w, r.h) * u.zoom;
    float2 point = origin + corner * size;

    VertexOut out;
    // Collapse instances that lie fully outside the canvas into one point so
    // the rasterizer skips them while zoomed in.
    bool outside = origin.x >= u.viewport.x || origin.y >= u.viewport.y ||
                   origin.x + size.x <= 0.0 || origin.y + size.y <= 0.0;
    if (outside) {
        out.position = float4(2.0, 2.0, 0.0, 1.0);
    } else {
        // Top-left origin in points to Metal NDC.
        float2 ndc = float2(point.x / u.viewport.x * 2.0 - 1.0,
                            1.0 - point.y / u.viewport.y * 2.0);
        out.position = float4(ndc, 0.0, 1.0);
    }
    out.local = corner * size;
    out.size = size;
    out.color = r.color;
    out.flags = r.flags;
    out.depth = r.depth;
    out.node = r.node;
    return out;
}

static float rounded_box(float2 p, float2 half_size, float radius) {
    float2 q = abs(p) - half_size + radius;
    return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - radius;
}

fragment float4 treemap_fragment(VertexOut in [[stage_in]],
                                 constant Uniforms &u [[buffer(0)]],
                                 constant Theme &t [[buffer(1)]]) {
    bool is_dir = (in.flags & kFlagDir) != 0;
    bool is_root = in.depth == 0;
    bool is_aggregate = (in.flags & kFlagAggregate) != 0;
    bool dark = t.canvas.w > 0.5;
    float3 kCanvas = t.canvas.rgb;
    float3 kAccent = t.accent.rgb;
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
    if (!dark) {
        // Light theme: same hues, lifted so dark labels stay legible.
        base = mix(base, float3(1.0), 0.22);
    }
    float3 rgb;
    if (is_root) {
        rgb = dark ? mix(kCanvas, float3(1.0), 0.015) : mix(kCanvas, float3(0.0), 0.015);
    } else if (is_aggregate) {
        // «N more items»: muted fill with a fine dot grid.
        float3 fill = mix(kCanvas, base, dark ? 0.32 : 0.40);
        float cell = 4.0 * u.scale;
        float2 g = fract(in.position.xy / cell) - 0.5;
        float dots = clamp(1.6 - length(g) * cell, 0.0, 1.0);
        rgb = mix(fill, dark ? float3(1.0) : float3(0.0), 0.10 * dots);
    } else if (is_dir) {
        float3 fill = mix(kCanvas, base, 0.18);
        float3 border = mix(kCanvas, base, 0.50);
        float border_width = max(px, 0.5);
        float edge = clamp((d + border_width) / px + 0.5, 0.0, 1.0);
        rgb = mix(fill, border, edge);
    } else {
        rgb = base;
    }

    if ((in.flags & kFlagNoPermission) != 0) {
        // Unreadable directory: desaturated with sparse cross-hatching.
        float period = 6.0 * u.scale;
        float a = abs(fract((in.position.x + in.position.y) / period) - 0.5);
        float b = abs(fract((in.position.x - in.position.y) / period) - 0.5);
        float hatch = clamp(1.5 - min(a, b) * period, 0.0, 1.0);
        rgb = mix(mix(rgb, kCanvas, 0.45), dark ? float3(0.0) : float3(0.35), 0.35 * hatch);
    }
    if ((in.flags & kFlagDataless) != 0) {
        rgb = mix(rgb, kCanvas, 0.55);  // iCloud placeholder: counted as 0 bytes
    }

    if ((in.flags & kFlagCleanable) != 0) {
        // 45-degree stripes in device pixels, anti-aliased over one pixel.
        float period = 7.0 * u.scale;
        float s = (in.position.x + in.position.y) * 0.70710678;
        float distance_to_center = abs(fract(s / period) - 0.5) * period;
        float stripe = clamp(period * 0.2 - distance_to_center + 0.5, 0.0, 1.0);
        rgb = mix(rgb, float3(1.0), 0.16 * stripe);
    }

    if ((in.flags & kFlagDimmed) != 0) {
        rgb = mix(rgb, kCanvas, 0.72);
    }

    bool hovered = !is_root && !is_aggregate && in.node == u.hoveredNode;
    bool selected = (in.flags & kFlagSelected) != 0 ||
                    (!is_root && !is_aggregate && in.node == t.selectedNode);
    bool matched = (in.flags & kFlagMatch) != 0;
    if (hovered && !is_dir) {
        rgb = mix(rgb, float3(1.0), dark ? 0.10 : 0.18);
    }
    if (selected || hovered || matched) {
        // Inner stroke hugging the rounded edge, anti-aliased over one pixel.
        float stroke = selected ? 2.0 : 1.5;
        float ring = clamp((d + stroke) / px + 0.5, 0.0, 1.0);
        float3 hover_tint = dark ? float3(1.0) : float3(0.08);
        float3 tint = (selected || matched) ? kAccent : hover_tint;
        float strength = selected ? 1.0 : (hovered ? 0.9 : 0.75);
        rgb = mix(rgb, tint, ring * strength);
    }

    return float4(rgb, coverage);
}
