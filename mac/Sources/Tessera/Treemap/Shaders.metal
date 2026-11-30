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

constant uint kOptionGlass = 1u << 0;

// Classic palette: low-saturation hues with roughly even lightness.
constant float3 kPalette[10] = {
    float3(0.384, 0.522, 0.678),  // 0: code (steel blue)
    float3(0.333, 0.580, 0.565),  // 1: build (teal)
    float3(0.451, 0.588, 0.443),  // 2: cache (sage)
    float3(0.588, 0.565, 0.380),  // 3: toolchain (olive)
    float3(0.663, 0.537, 0.369),  // 4: application (ochre)
    float3(0.675, 0.463, 0.408),  // 5: media (clay)
    float3(0.659, 0.447, 0.537),  // 6: document (rose)
    float3(0.553, 0.475, 0.667),  // 7: sync (mauve)
    float3(0.443, 0.494, 0.698),  // 8: system (indigo)
    float3(0.478, 0.533, 0.584),  // 9: other (slate)
};

// Smoked-glass architectural palette: mineral & deep jewel tints over slate glass.
constant float3 kGlassPalette[10] = {
    float3(0.310, 0.486, 0.710),  // 0: code (mineral steel blue)
    float3(0.620, 0.431, 0.302),  // 1: build (smoked bronze / amber)
    float3(0.573, 0.533, 0.306),  // 2: cache (muted olive gold)
    float3(0.255, 0.537, 0.404),  // 3: toolchain (deep forest emerald)
    float3(0.463, 0.349, 0.588),  // 4: application (smoked amethyst)
    float3(0.569, 0.318, 0.392),  // 5: media (muted burgundy rose)
    float3(0.412, 0.455, 0.522),  // 6: document (architectural slate)
    float3(0.251, 0.506, 0.549),  // 7: sync (frosted deep teal)
    float3(0.333, 0.396, 0.565),  // 8: system (smoky indigo)
    float3(0.369, 0.416, 0.478),  // 9: other (cool smoked glass)
};

static float glass_grain(float2 pixel_pos) {
    float n = fract(sin(dot(floor(pixel_pos), float2(12.9898, 78.233))) * 43758.5453);
    return n - 0.5;
}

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
    bool glass = (t.options & kOptionGlass) != 0;
    float3 kCanvas = t.canvas.rgb;
    float3 kAccent = t.accent.rgb;
    float px = 1.0 / max(u.scale, 1.0);  // one device pixel in points

    float inset = is_root ? 0.0 : (glass ? (is_dir ? 0.85 : 0.60) : (is_dir ? 0.5 : 0.75));
    float2 half_size = max(in.size * 0.5 - inset, float2(0.0));
    float radius = is_root ? 0.0 : min(glass ? (is_dir ? 2.5 : 1.5) : (is_dir ? 4.0 : 3.0), min(half_size.x, half_size.y));
    float d = rounded_box(in.local - in.size * 0.5, half_size, radius);
    float coverage = clamp(0.5 - d / px, 0.0, 1.0);
    if (coverage <= 0.0) {
        discard_fragment();
    }

    float3 base = glass ? kGlassPalette[in.color % 10u] : kPalette[in.color % 10u];
    if (!dark && !glass) {
        // Classic light theme: same hues, lifted so dark labels stay legible.
        base = mix(base, float3(1.0), 0.22);
    }
    float3 rgb;
    if (glass) {
        float2 uv = clamp((in.local - inset) / max(in.size - inset * 2.0, float2(1.0)), 0.0, 1.0);
        float top_dist = in.local.y - inset;
        float bottom_dist = (in.size.y - inset) - in.local.y;
        float left_dist = in.local.x - inset;
        float right_dist = (in.size.x - inset) - in.local.x;
        float grain = glass_grain(in.position.xy) * (dark ? 0.012 : 0.008);

        if (is_root) {
            rgb = kCanvas;
        } else if (is_aggregate) {
            // Frosted micro-grid glass tile for merged small items.
            float3 fill = dark ? mix(kCanvas, base, 0.24) : mix(kCanvas, base, 0.16);
            float cell = 4.5 * u.scale;
            float2 g = fract(in.position.xy / cell) - 0.5;
            float dots = clamp(1.35 - length(g) * cell, 0.0, 1.0);
            rgb = mix(fill, dark ? float3(0.85, 0.90, 0.98) : float3(0.15, 0.20, 0.28), 0.10 * dots);
            float edge = clamp((d + max(px, 0.6)) / px + 0.5, 0.0, 1.0);
            float3 rim = dark ? mix(kCanvas, base, 0.42) : mix(kCanvas, base, 0.36);
            rgb = mix(rgb, rim, edge * 0.65);
        } else if (is_dir) {
            // Smoked-glass architectural container with overhead specular top rim.
            float3 body = dark ? mix(kCanvas, base, 0.20) : mix(float3(1.0), base, 0.13);
            float sheen = pow(1.0 - uv.y, 2.2) * (dark ? 0.038 : 0.045);
            body = mix(body, dark ? float3(0.88, 0.93, 1.0) : float3(1.0), sheen);

            // Subtle frosted header pane strip at the top of directory panels.
            float strip_h = min(18.0, in.size.y * 0.25);
            if (in.size.y >= 26.0 && top_dist <= strip_h) {
                body = mix(body, dark ? mix(base, float3(1.0), 0.25) : float3(1.0), dark ? 0.08 : 0.35);
            }

            // Crisp 1px perimeter frosted bevel.
            float border_w = max(px, 0.75);
            float edge = clamp((d + border_w) / px + 0.5, 0.0, 1.0);
            float3 border_col = dark ? mix(kCanvas, base, 0.56) : mix(kCanvas, base, 0.46);
            rgb = mix(body, border_col, edge);

            // Signature luminous top-edge specular accent rim (stronger on depth 1 panels).
            float top_rim_h = in.depth == 1u ? max(1.6, px * 2.0) : max(1.0, px * 1.3);
            float top_rim = clamp(1.0 - max(top_dist - (top_rim_h - px), 0.0) / px, 0.0, 1.0);
            float3 specular = dark ? mix(base, float3(0.95, 0.98, 1.0), in.depth == 1u ? 0.32 : 0.18)
                                   : mix(base, float3(0.10, 0.14, 0.22), 0.15);
            rgb = mix(rgb, specular, top_rim * (in.depth == 1u ? 0.88 : 0.55));
            rgb += grain * 0.6;
        } else {
            // Leaf pane: translucent smoked glass with soft sheen + machined 1px bevel.
            float3 pane = dark ? mix(kCanvas, base, 0.44) : mix(float3(0.98, 0.99, 1.0), base, 0.34);
            float sheen = pow(1.0 - uv.y, 1.7) * (dark ? 0.055 : 0.085);
            pane = mix(pane, float3(1.0), sheen);

            // Top & left catchlight vs bottom & right subtle recessed glass groove.
            float bevel_w = max(px, 0.75);
            float top_catch = clamp(1.0 - max(top_dist - (bevel_w - px), 0.0) / px, 0.0, 1.0);
            float left_catch = clamp(1.0 - max(left_dist - (bevel_w - px), 0.0) / px, 0.0, 1.0);
            float bot_shade = clamp(1.0 - max(bottom_dist - (bevel_w - px), 0.0) / px, 0.0, 1.0);
            float right_shade = clamp(1.0 - max(right_dist - (bevel_w - px), 0.0) / px, 0.0, 1.0);

            pane = mix(pane, float3(1.0), max(top_catch, left_catch * 0.55) * (dark ? 0.14 : 0.38));
            pane = mix(pane, dark ? float3(0.02, 0.03, 0.05) : mix(base, float3(0.10, 0.14, 0.22), 0.45),
                       max(bot_shade, right_shade * 0.75) * (dark ? 0.36 : 0.18));
            rgb = pane + grain;
        }
    } else if (is_root) {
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
        // 45-degree stripes in device pixels; glass mode uses finer etched lines.
        float period = (glass ? 5.5 : 7.0) * u.scale;
        float s = (in.position.x + in.position.y) * 0.70710678;
        float distance_to_center = abs(fract(s / period) - 0.5) * period;
        float width_ratio = glass ? 0.14 : 0.20;
        float stripe = clamp(period * width_ratio - distance_to_center + 0.5, 0.0, 1.0);
        float3 etch_tint = (glass && !dark) ? float3(0.12, 0.18, 0.26) : float3(1.0);
        float etch_alpha = glass ? (dark ? 0.12 : 0.14) : 0.16;
        rgb = mix(rgb, etch_tint, etch_alpha * stripe);
    }

    if ((in.flags & kFlagDimmed) != 0) {
        rgb = mix(rgb, kCanvas, glass ? 0.76 : 0.72);
    }

    bool hovered = !is_root && !is_aggregate && in.node == u.hoveredNode;
    bool selected = (in.flags & kFlagSelected) != 0 ||
                    (!is_root && !is_aggregate && in.node == t.selectedNode);
    bool matched = (in.flags & kFlagMatch) != 0;
    if (hovered && !is_dir) {
        rgb = mix(rgb, float3(1.0), glass ? (dark ? 0.11 : 0.22) : (dark ? 0.10 : 0.18));
    }
    if (selected || hovered || matched) {
        // Inner stroke hugging the rounded edge, anti-aliased over one pixel.
        float stroke = selected ? 2.0 : 1.5;
        float ring = clamp((d + stroke) / px + 0.5, 0.0, 1.0);
        float3 hover_tint = dark ? float3(0.95, 0.97, 1.0) : float3(0.08, 0.12, 0.18);
        float3 tint = (selected || matched) ? kAccent : hover_tint;
        float strength = selected ? 1.0 : (hovered ? 0.9 : 0.75);
        rgb = mix(rgb, tint, ring * strength);
    }

    return float4(clamp(rgb, 0.0, 1.0), coverage);
}
