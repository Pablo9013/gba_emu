#version 460 core
#include <flutter/runtime_effect.glsl>

// Scanline filter: nearest-neighbour base (sharp pixels) with each GBA source
// row darkened toward its edges. uIntensity 0..1 controls the darkening.
precision mediump float;

uniform vec2 uSize;       // destination draw size, in pixels
uniform vec2 uOffset;     // destination top-left, in pixels (fragcoord origin)
uniform float uIntensity; // 0..1
uniform sampler2D uTex;   // the 240x160 game frame

out vec4 fragColor;

const vec2 kGba = vec2(240.0, 160.0);
const float kPi = 3.14159265;

void main() {
    vec2 uv = (FlutterFragCoord().xy - uOffset) / uSize;
    vec2 px = uv * kGba;
    // Nearest sample keeps pixel art crisp.
    vec2 uvN = (floor(px) + 0.5) / kGba;
    vec4 c = texture(uTex, uvN);
    // 1.0 at a row's centre, 0.0 at its boundaries.
    float s = abs(sin(px.y * kPi));
    float b = 1.0 - uIntensity * (1.0 - s);
    fragColor = vec4(c.rgb * b, c.a);
}
