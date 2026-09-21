#include "common.glsl"

// Position the FragCoord origin to the upper left
// so as to align with our texture's directionality.
layout(origin_upper_left) in vec4 gl_FragCoord;

layout(binding = 0) uniform sampler2D image;
layout(binding = 1) uniform sampler2D chroma_image;

layout(binding = 1, std430) readonly buffer media_tint_cells {
    uint media_tint[];
};

flat in vec4 bg_color;
flat in vec2 offset;
flat in vec2 scale;
flat in float opacity;
flat in uint repeat;
flat in uint nv12;
flat in uint full_range;
flat in uint overlay;

layout(location = 0) out vec4 out_FragColor;

bool media_tinted() {
    uvec2 grid_size = unpack2u16(grid_size_packed_2u16);
    ivec2 grid_pos = ivec2(floor((gl_FragCoord.xy - grid_padding.wx) / cell_size));

    // Clamp x position, extends edge bg colors in to padding on sides.
    if (grid_pos.x < 0) {
        if ((padding_extend & EXTEND_LEFT) != 0) {
            grid_pos.x = 0;
        } else {
            return false;
        }
    } else if (grid_pos.x > grid_size.x - 1) {
        if ((padding_extend & EXTEND_RIGHT) != 0) {
            grid_pos.x = int(grid_size.x) - 1;
        } else {
            return false;
        }
    }

    // Clamp y position if we should extend, otherwise discard if out of bounds.
    if (grid_pos.y < 0) {
        if ((padding_extend & EXTEND_UP) != 0) {
            grid_pos.y = 0;
        } else {
            return false;
        }
    } else if (grid_pos.y > grid_size.y - 1) {
        if ((padding_extend & EXTEND_DOWN) != 0) {
            grid_pos.y = int(grid_size.y) - 1;
        } else {
            return false;
        }
    }

    return media_tint[grid_pos.y * int(grid_size.x) + grid_pos.x] != 0u;
}

void main() {
    if (overlay != 0u && !media_tinted()) {
        out_FragColor = vec4(0.0);
        return;
    }

    bool use_linear_blending = (bools & USE_LINEAR_BLENDING) != 0;

    // Our texture coordinate is based on the screen position, offset by the
    // dest rect origin, and scaled by the ratio between the dest rect size
    // and the original texture size, which effectively scales the original
    // size of the texture to the dest rect size.
    vec2 tex_coord = (gl_FragCoord.xy - offset) * scale;

    vec2 tex_size = textureSize(image, 0);

    // If we need to repeat the texture, wrap the coordinates.
    if (repeat != 0) {
        tex_coord = mod(mod(tex_coord, tex_size) + tex_size, tex_size);
    }

    vec4 rgba;
    // If we're out of bounds, we have no color,
    // otherwise we sample the texture for it.
    if (any(lessThan(tex_coord, vec2(0.0))) ||
            any(greaterThan(tex_coord, tex_size)))
    {
        rgba = vec4(0.0);
    } else {
        // We divide by the texture size to normalize for sampling.
        if (nv12 != 0u) {
            vec2 tex_pixels = vec2(textureSize(image, 0));
            float y = texture(image, clamp(tex_coord, vec2(0.5), tex_pixels - 0.5) / tex_pixels).r;
            vec2 chroma_pixels = vec2(textureSize(chroma_image, 0));
            vec2 uv = texture(chroma_image, clamp(tex_coord * 0.5, vec2(0.5), chroma_pixels - 0.5) / chroma_pixels).rg;
            if (full_range != 0u) {
                uv -= vec2(128.0 / 255.0);
            } else {
                y = (y - 16.0 / 255.0) * (255.0 / 219.0);
                uv = (uv - vec2(128.0 / 255.0)) * (255.0 / 224.0);
            }
            float u = uv.x;
            float v = uv.y;
            rgba = vec4(clamp(vec3(y + 1.5748 * v, y - 0.187324 * u - 0.468124 * v, y + 1.8556 * u), 0.0, 1.0), 1.0);
            if (use_linear_blending) rgba = linearize(rgba);
        } else {
            rgba = texture(image, tex_coord / tex_size);
        }

        if (nv12 == 0u && !use_linear_blending) {
            rgba = unlinearize(rgba);
        }

        rgba.rgb *= rgba.a;
    }

    if (overlay != 0u) {
        out_FragColor = rgba * opacity;
        return;
    }

    // Multiply it by the configured opacity, but cap it at
    // the value that will make it fully opaque relative to
    // the background color alpha, so it isn't overexposed.
    rgba *= min(opacity, 1.0 / bg_color.a);

    // Blend it on to a fully opaque version of the background color.
    rgba += max(vec4(0.0), vec4(bg_color.rgb, 1.0) * vec4(1.0 - rgba.a));

    // Multiply everything by the background color alpha.
    rgba *= bg_color.a;

    out_FragColor = rgba;
}
