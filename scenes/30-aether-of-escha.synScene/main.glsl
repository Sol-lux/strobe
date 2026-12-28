// ESCHA Aether: the aether fluid from ESCHA, rebuilt as a Strobe scene.
//
// Four small passes come first, so the big ones do not repeat their work:
//   "clock"  one row of 4 pixels: the time step, where the camera is going, and
//            the mirrors.
//   "hills"  a 256x256 tile of random heights. Smooth noise is one read of it.
//   "flow"   the swirl and the echo's warp, one pixel per cell.
//   "cores"  how much the swirl spins there, one pixel per cell.
// Then "aether" is the memory: how much aether is at each point. Every
// frame it is carried along by the swirl, thinned, and topped up.
// "echo_buf" is the feedback: it remembers its own last frame, pulls that
// toward you with a zoom, a twist and a warp, and lays the new aether on top.
// "ground" finds where each line of sight meets the relief, once per
// 2x2 block of the echo's pixels, as Sandra's s2 fluid grid does.
// The final pass is the picture: it treats the result as solid relief, looks
// at it in perspective, and colours it.
//
// The buffers are 16-bit, which an integrated GPU reads several times faster
// than 32-bit. Slow fades need finer steps than 16 bits have, so each amount is
// kept in two channels, coarse and fine (see "split").
//
// With dive, echo, relief, twist, warp and depth_hue all at 0 it is the flat
// scene it was before it had depth.
//
// With mirror on, only one wedge of the screen is worked out, and the rest of
// the big buffers is left empty: that is what makes it cheaper. The picture
// folds the whole screen into the wedge.
//
// Distances are in CELLS, as in Sandra. The screen is 180 cells tall.

const float ROWS = 180.0;

vec2 screenCells() { return vec2(ROWS * 16.0 / 9.0, ROWS); }

// ---- 1. Noise: ESCHA's churnHash and aeNoiseGrad (fluid.frag) -----------

float churnHash(ivec2 c) {
    uint h = uint(c.x) * 73856093u ^ uint(c.y) * 19349663u;
    h = (h ^ (h >> 13)) * 1274126177u;
    return float(h ^ (h >> 16)) * (1.0 / 4294967296.0);
}

// Smooth random hills. x is the height, yz is the slope.
// The fade curve is one step smoother than ESCHA's (quintic, not cubic): at
// this size the cubic's crease along every lattice line shows in the eddy glow.
vec3 noiseGrad(vec2 p) {
    ivec2 i = ivec2(floor(p));
    vec2 f = fract(p);
    vec2 u = f * f * f * (f * (f * 6.0 - 15.0) + 10.0);
    vec2 du = 30.0 * f * f * (1.0 - f) * (1.0 - f);
    float a = churnHash(i),               b = churnHash(i + ivec2(1, 0));
    float c = churnHash(i + ivec2(0, 1)), d = churnHash(i + ivec2(1, 1));
    float n = mix(mix(a, b, u.x), mix(c, d, u.x), u.y);
    return vec3(n, du.x * mix(b - a, d - c, u.y), du.y * mix(c - a, d - b, u.x));
}

// The same hills without the slope, from the "hills" tile: the blend between
// four heights is done by the texture unit. The tile repeats every 256 hills.
float noiseAt(vec2 p) {
    vec2 i = floor(p), f = p - i;
    vec2 u = f * f * f * (f * (f * 6.0 - 15.0) + 10.0);
    return texture(hills, (i + u + 0.5) / 256.0).r;
}

// An amount in two channels: steps of 1/1024 (or 1/32 for an age), and the rest.
vec2 split(float x, float steps) {
    float coarse = floor(x * steps) / steps;
    return vec2(coarse, x - coarse);
}

// ---- 2. Swirl: ESCHA's stream function ----------------------------------

// Flow in cells per second. Walking ACROSS the slope of the hills, never up or
// down it, goes round and round: that is a swirl, and it can't pile fluid up.
// The two layers are tilted, or the noise's square grid shows as boxy swirls.
const mat2 TILT_A = mat2(0.88, 0.48, -0.48, 0.88);
const mat2 TILT_B = mat2(0.28, 0.96, -0.96, 0.28);

vec2 swirlAt(vec2 q) {
    vec3 big   = noiseGrad(TILT_A * q / swirl_size + vec2(53.7, -TIME * 0.12));
    vec3 small = noiseGrad(TILT_B * q / (swirl_size * 0.41) + vec2(11.3 + TIME * 0.17, 7.9));
    // vector * matrix tilts each slope back to screen directions.
    vec2 slope = big.yz * TILT_A + 0.45 * small.yz * TILT_B;
    return vec2(slope.y, -slope.x) * churn * (1.0 + 1.5 * react * syn_BassLevel);
}

// ---- 2a. Mirrors: a kaleidoscope you can sweep ---------------------------

// The angles that fold evenly all the way round are sticky: within 1.5 degrees
// of one, the mirrors rest on it. Between two of them the sweep runs a little
// faster to make up for it, so nothing jumps. Below 60 nothing changes.
float stickyMirror() {
    const float[5] EVEN = float[5](90.0, 120.0, 135.0, 144.0, 150.0);
    const float HOLD = 1.5;
    float x = min(mirror, 170.0);
    if (x <= 60.0) { return x; }
    float from = 60.0, edge = 60.0;
    for (int i = 0; i < 5; i++) {
        float even = EVEN[i];
        if (x < even - HOLD) { return mix(from, even, (x - edge) / (even - HOLD - edge)); }
        if (x <= even + HOLD) { return even; }
        from = even;
        edge = even + HOLD;
    }
    return mix(from, 170.0, (x - edge) / (170.0 - edge));
}

// Two mirrors meet at a hinge. One lies level, the other closes on it by
// mirror degrees, and between them is the wedge. Over the first 20 degrees the
// hinge rises from the bottom of the screen to its middle, so it starts from
// the plain picture without a jump.
// xy points out of the wedge through the closing mirror, z is the hinge's
// height in cells, w is the wedge's angle (0 is no mirroring).
vec4 findMirrors() {
    if (mirror < 0.05) { return vec4(0.0); }
    float open = radians(180.0 - stickyMirror());
    return vec4(-sin(open), cos(open), 0.5 * ROWS * smoothstep(0.0, 20.0, mirror), open);
}
vec4 mirrorsNow() { return texelFetch(clock, ivec2(2, 0), 0); }
// The last frame's buffers were folded by the last frame's mirrors. Reading
// them that way lets mirror move during play without a black gap.
vec4 mirrorsBefore() { return texelFetch(clock, ivec2(3, 0), 0); }

vec2 hinge(vec4 m) { return vec2(0.5 * screenCells().x, m.z); }
vec2 bounce(vec2 p, vec4 m) {
    p.y = abs(p.y);
    return p - 2.0 * max(dot(p, m.xy), 0.0) * m.xy;
}
// For a point in the wedge or just past its edge.
vec2 tuck(vec2 q, vec4 m) {
    if (m.w == 0.0) { return q; }
    return hinge(m) + bounce(bounce(q - hinge(m), m), m);
}
// For a point anywhere. The angle runs up and down the wedge like a zigzag,
// counted from the level mirror both ways, so any wedge angle meets itself
// behind the hinge without a seam. The screen's edges are mirrors too, for
// the corners that would fold to a place off the screen.
vec2 fold(vec2 q, vec4 m) {
    if (m.w == 0.0) { return q; }
    vec2 p = q - hinge(m);
    float turn = abs(atan(p.y, p.x + (p == vec2(0.0) ? 1.0 : 0.0)));
    turn = m.w - abs(mod(turn, 2.0 * m.w) - m.w);
    q = hinge(m) + length(p) * vec2(cos(turn), sin(turn));
    for (int i = 0; i < 2; i++) {
        q = abs(q);
        q = tuck(screenCells() - abs(screenCells() - q), m);
    }
    return q;
}
// More than a cell outside the wedge: nothing ever reads this pixel.
bool unseen(vec2 q, vec4 m) {
    if (m.w == 0.0) { return false; }
    vec2 p = q - hinge(m);
    return dot(p, m.xy) > 1.0 || p.y < -1.0;
}

// ---- 2b. Depth: the camera flies into a wandering vanishing point --------

vec2 findVanishing() {
    vec2 sway = vec2(sin(TIME * 0.11) + 0.5 * sin(TIME * 0.27 + 1.0), cos(TIME * 0.09) + 0.5 * sin(TIME * 0.21));
    return screenCells() * (0.5 + drift * vec2(0.13, 0.11) * sway);
}

// How fast things grow as they come nearer, per second. Kicks push it.
float diveRate() { return dive * (1.0 + 1.2 * react * syn_BassHits); }

// The "clock" pass. Left: the time, the time step, the vanishing point.
// Next: how the camera's move turns and shrinks the picture in one step.
// Last two: the mirrors now, and one frame ago.
vec4 tick() {
    float dt = clamp(TIME - texelFetch(clock, ivec2(0), 0).r, 0.0, 0.05);
    if (gl_FragCoord.x < 1.0) { return vec4(TIME, dt, fold(findVanishing(), findMirrors())); }
    if (gl_FragCoord.x > 3.0) { return texelFetch(clock, ivec2(2, 0), 0); }
    if (gl_FragCoord.x > 2.0) { return findMirrors(); }
    float a = -twist * dt;
    return vec4(vec2(cos(a), sin(a)) * exp(-diveRate() * dt), 0.0, 1.0);
}
float timeStep() { return texelFetch(clock, ivec2(0), 0).g; }
vec2 vanishing() { return texelFetch(clock, ivec2(0), 0).ba; }

// Where the thing now at q was, one step ago, if only the camera moved.
vec2 undive(vec2 q) {
    if (dive == 0.0 && twist == 0.0) { return q; }
    vec2 c = vanishing(), m = texelFetch(clock, ivec2(1, 0), 0).rg;
    return c + mat2(m.x, m.y, -m.y, m.x) * (q - c);
}

// The "flow" pass. xy is the swirl, zw a slow, large one that melts the old
// layers as they come.
vec4 flowMap(vec2 q) {
    vec3 bend = noiseGrad(TILT_A * q / 48.0 + vec2(TIME * 0.07, 21.4));
    vec3 curl = noiseGrad(TILT_B * q / 21.0 + vec2(5.1, -TIME * 0.11));
    vec2 slope = bend.yz * TILT_A + 0.5 * curl.yz * TILT_B;
    vec2 melt = vec2(slope.y, -slope.x) * warp * 16.0 * (1.0 + react * syn_MidLevel);
    return vec4(swirlAt(q), melt);
}
vec4 flowAt(vec2 q) { return texture(flow, q / screenCells()); }

// The "cores" pass. x is where the flow spins more than it shears
// (Okubo-Weiss), y a slow noise that sets the shimmer's timing.
vec4 coreMap(vec2 q) {
    vec2 dx = (swirlAt(q + vec2(2.0, 0.0)) - swirlAt(q - vec2(2.0, 0.0))) * 0.25;
    vec2 dy = (swirlAt(q + vec2(0.0, 2.0)) - swirlAt(q - vec2(0.0, 2.0))) * 0.25;
    float spin = dx.y - dy.x;
    float shear = length(vec2(dx.x - dy.y, dx.y + dy.x));
    return vec4((spin * spin - shear * shear) / 30.0, noiseGrad(q / 40.0).x, 0.0, 1.0);
}

// ---- 3. Move the aether ------------------------------------------

float blob(vec2 q, vec2 centre, float radius) {
    vec2 d = (q - centre) / radius;
    return exp(-dot(d, d));
}

// Read the aether between pixels without softening it. Plain texture() averages
// neighbours, and doing that 60 times a second melts all detail. This is a
// Catmull-Rom filter: it fits a curve through 4x4 pixels (in 9 reads).
vec2 sharpRead(sampler2D tex, vec2 uv) {
    vec2 res = vec2(textureSize(tex, 0));
    vec2 pos = uv * res;
    vec2 mid = floor(pos - 0.5) + 0.5;
    vec2 f = pos - mid;
    vec2 w0 = f * (-0.5 + f * (1.0 - 0.5 * f));
    vec2 w1 = 1.0 + f * f * (-2.5 + 1.5 * f);
    vec2 w2 = f * (0.5 + f * (2.0 - 1.5 * f));
    vec2 w3 = f * f * (-0.5 + 0.5 * f);
    vec2 w12 = w1 + w2;
    vec2 a = (mid - 1.0) / res, b = (mid + w2 / w12) / res, c = (mid + 2.0) / res;
    vec2 sum =
        (texture(tex, vec2(a.x, a.y)).rg * w0.x + texture(tex, vec2(b.x, a.y)).rg * w12.x + texture(tex, vec2(c.x, a.y)).rg * w3.x) * w0.y +
        (texture(tex, vec2(a.x, b.y)).rg * w0.x + texture(tex, vec2(b.x, b.y)).rg * w12.x + texture(tex, vec2(c.x, b.y)).rg * w3.x) * w12.y +
        (texture(tex, vec2(a.x, c.y)).rg * w0.x + texture(tex, vec2(b.x, c.y)).rg * w12.x + texture(tex, vec2(c.x, c.y)).rg * w3.x) * w3.y;
    return max(sum, 0.0);
}

// Poured aether is streaky, so the swirl has threads to draw out.
float streaks(vec2 q) {
    float n = noiseAt(q / 4.0 + vec2(0.0, TIME * 1.5)) * 0.6 + noiseAt(TILT_B * q / 1.8) * 0.4;
    return 2.2 * smoothstep(0.42, 0.62, n);
}

vec4 moveAether(vec2 q, vec4 mirrors) {
    vec2 size = screenCells();

    float dt = timeStep();

    // "What is here now was upstream a moment ago." Look half a step back
    // first, then use the flow there: that keeps the curls tight.
    vec2 middle = q - 0.5 * dt * flowAt(q).xy;
    vec2 from = q - dt * flowAt(middle).xy;
    vec2 parts = sharpRead(aether, fold(undive(from), mirrorsBefore()) / size);
    float amount = parts.x + parts.y;
    amount *= exp(-(fade + 0.9 * dive) * dt);   // growing as it nears spreads it thinner

    float grain = streaks(q);

    // Four slow wandering springs, so it never runs dry. When diving they sit
    // near the vanishing point, small, because new aether is far away.
    float far = smoothstep(0.0, 0.25, dive);
    vec2 home = mix(vec2(0.5), vanishing() / size, far);
    for (int k = 0; k < 4; k++) {
        float t = TIME * 0.23 + float(k) * 1.5708;
        vec2 c = size * (home + vec2(0.34 * cos(t), 0.30 * sin(t * 1.7 + float(k))) * mix(1.0, 0.62, far));
        amount += blob(q, fold(c, mirrors), mix(17.0, 11.0, far)) * supply * 2.2 * grain * dt;
    }

    // Each kick drops a blob somewhere new.
    float beat = floor(syn_BeatTime);
    vec2 spot = size * (0.15 + 0.7 * vec2(churnHash(ivec2(int(beat), 3)), churnHash(ivec2(int(beat), 8))));
    amount += blob(q, fold(spot, mirrors), 16.0) * syn_BassHits * react * supply * 5.0 * grain * dt;

    return vec4(split(min(amount, 1.4), 1024.0), 0.0, 1.0);
}

// ---- 3b. The ping-pong feedback ----------------------------------

// xy is the relief's height, zw its age in seconds (0 = new = far), each split.
vec2 layerAt(vec2 q) {
    vec4 parts = texture(echo_buf, q / screenCells());
    return parts.xz + parts.yw;
}

vec4 pullEcho(vec2 q) {
    vec2 parts = texture(aether, q / screenCells()).rg;
    float now = parts.x + parts.y;
    float dt = timeStep();

    vec2 melt = flowAt(q).zw;

    // A plain, slightly soft read: layers go out of focus as they come near,
    // like a camera lens. They also wear away from the thin parts inward, so
    // gaps stay open between the threads and you see through to the next layer.
    vec2 old = layerAt(fold(undive(q - melt * dt), mirrorsBefore()));
    old.r = max(old.r * exp(-dt / max(echo * 1.6, 0.001)) - 0.09 * dt, 0.0) * step(0.001, echo);

    // The old layer shows wherever it stands higher than the new aether.
    float fresh = smoothstep(-0.06, 0.06, now - old.r);
    return vec4(split(max(now, old.r), 1024.0), split(min(mix(old.g + dt, 0.0, fresh), 20.0), 32.0));
}

// ---- 4. The picture: ESCHA's aether look --------------------------------

float shimmerAt(vec2 q) {
    return noiseAt(q / 9.0 + TIME * vec2(0.25, 0.14)) * 0.55
         + noiseAt(q / 3.4 + vec2(47.3, 83.1) + TIME * vec2(-0.37, 0.45)) * 0.45;
}

// Turn a colour round the wheel; greys stay grey. 1.0 is a full turn.
vec3 turnHue(vec3 c, float turns) {
    float a = turns * 6.2831853;
    vec3 grey = vec3(0.57735);
    return c * cos(a) + cross(grey, c) * sin(a) + grey * dot(grey, c) * (1.0 - cos(a));
}

float heightAt(vec2 q) { return layerAt(q).x; }
float solid(float h) { return smoothstep(0.0, 0.9, h); }

// Look at the relief in perspective. High ground is nearer, so it is drawn
// further out from the vanishing point: walk down the line of sight from the
// top until it goes into the ground.
float groundLevel(vec2 q) {
    vec2 c = vanishing();
    vec2 ray = q - c;
    float lean = relief * 0.35;
    const int STEPS = 20;
    float above = 1.0, under = 0.0;
    for (int i = 0; i <= STEPS; i++) {
        float level = 1.0 - float(i) / float(STEPS);
        if (solid(heightAt(c + ray / (1.0 + lean * level))) >= level) { under = level; break; }
        above = level;
    }
    // Close in on the exact spot, or steep walls show the steps as terraces.
    for (int i = 0; i < 6; i++) {
        float level = 0.5 * (above + under);
        if (solid(heightAt(c + ray / (1.0 + lean * level))) >= level) { under = level; } else { above = level; }
    }
    return under;
}

// The search runs once per block, in "ground". Each pixel blends the four
// blocks round it where they agree. At an edge, where they differ, it searches
// for itself, so the edge stays sharp.
vec2 lookDown(vec2 q) {
    vec2 c = vanishing(), ray = q - c;
    float lean = relief * 0.35;
    ivec2 last = textureSize(ground, 0) - 1;
    vec2 at = q / screenCells() * vec2(last + 1) - 0.5;
    ivec2 i = ivec2(floor(at));
    vec2 f = fract(at);
    float g00 = texelFetch(ground, clamp(i, ivec2(0), last), 0).r;
    float g10 = texelFetch(ground, clamp(i + ivec2(1, 0), ivec2(0), last), 0).r;
    float g01 = texelFetch(ground, clamp(i + ivec2(0, 1), ivec2(0), last), 0).r;
    float g11 = texelFetch(ground, clamp(i + ivec2(1, 1), ivec2(0), last), 0).r;
    float low = min(min(g00, g10), min(g01, g11)), high = max(max(g00, g10), max(g01, g11));
    float under;
    if (high - low > 0.06) {
        under = groundLevel(q);
    } else {
        under = mix(mix(g00, g10, f.x), mix(g01, g11, f.x), f.y);
    }
    return c + ray / (1.0 + lean * under);
}

// How much light gets past the higher ground on the lamp's side.
float shadowAt(vec2 q, vec4 mirrors) {
    float h = solid(heightAt(q)), block = 0.0;
    for (int i = 1; i <= 6; i++) {
        float s = float(i) * 1.6;
        block = max(block, solid(heightAt(tuck(q + vec2(-0.64, 0.77) * s, mirrors))) - h - s * 0.035);
    }
    return 1.0 - min(relief, 1.0) * 0.7 * smoothstep(0.0, 0.35, block);
}

vec4 picture() {
    vec2 size = screenCells();
    vec2 q = _uv * size;
    if (pixel_size >= 0.5) { q = (floor(q / pixel_size) + 0.5) * pixel_size; }

    vec4 mirrors = mirrorsNow();
    q = fold(q, mirrors);

    vec2 seen = q;
    if (relief > 0.001) { q = lookDown(q); }

    vec2 layer = layerAt(q);
    float amount = layer.r;
    vec2 v = flowAt(q).xy;
    vec2 eddy = texture(cores, q / size).rg;

    // Two copies of the shimmer ride the flow, half a cycle apart. Each fades
    // out before it stretches too far, so the pattern flows for ever.
    float phaseA = fract(TIME / 1.2 + eddy.y);
    float phaseB = fract(phaseA + 0.5);
    float useA = 1.0 - abs(2.0 * phaseA - 1.0);
    float shimmer = mix(shimmerAt(q - v * phaseB * 0.6), shimmerAt(q - v * phaseA * 0.6), useA);

    // Body: the silver substance, thicker where there is more aether.
    vec3 body = mix(vec3(0.28, 0.35, 0.32), vec3(0.78, 0.85, 0.82), smoothstep(0.22, 0.62, shimmer));
    float cover = smoothstep(0.05, 0.40, amount);

    // Treat the amount as a height and light it from the top left: the side of
    // a thread facing the light is bright, the far side dark.
    vec2 e = vec2(0.35, 0.0);
    vec2 rise = vec2(heightAt(q + e.xy) - heightAt(q - e.xy), heightAt(q + e.yx) - heightAt(q - e.yx));
    vec3 normal = normalize(vec3(-rise * (5.0 + 4.0 * relief), 1.0));
    float light = max(dot(normal, normalize(vec3(-0.5, 0.6, 0.65))), 0.0);
    vec3 col = mix(vec3(0.010, 0.020, 0.028), body * (0.12 + 0.35 * amount) * (0.35 + 1.3 * light), cover);
    col += vec3(0.75, 1.0, 0.9) * pow(light, 24.0) * cover * 0.35 * smoothstep(0.02, 0.2, length(rise));

    // Light: added on top, so it glows instead of tinting.
    vec3 mint = vec3(0.40, 1.00, 0.70);
    col += mint * smoothstep(0.66, 0.95, shimmer) * cover * (0.4 + 2.0 * react * syn_HighLevel);

    // Eddy cores: only the edges of threads light up there; filling the core in
    // makes a disc.
    float core = max(eddy.x, 0.0);
    col += mint * (core * core / (core * core + 1.0)) * cover * smoothstep(0.03, 0.30, length(rise)) * eddy_glow;

    // Depth cues: shadows, and the far end sinking into the dark.
    if (relief > 0.001) { col *= shadowAt(q, mirrors); }
    float near = length(seen - vanishing()) / size.y;
    col *= mix(1.0, 0.35 + 1.45 * smoothstep(0.0, 0.7, near), min(dive * 2.0, 1.0) * haze);

    // Body light picks up colour with age: silver far away, tinted when near.
    float aged = depth_hue * smoothstep(0.0, 1.0, layer.g);
    col *= mix(vec3(1.0), vec3(0.25, 0.95, 1.35), aged);

    // Older layers have come further, so their colour has turned further.
    return vec4(max(turnHue(col, hue + depth_hue * layer.g * 0.22), 0.0), 1.0);
}

vec4 renderMain(void) {
    vec2 q = _uv * screenCells();
    if (PASSINDEX == 0) { return tick(); }
    if (PASSINDEX == 1) { return vec4(churnHash(ivec2(gl_FragCoord.xy)), 0.0, 0.0, 1.0); }
    if (PASSINDEX == 2) { return flowMap(q); }
    if (PASSINDEX == 3) { return coreMap(q); }
    if (PASSINDEX >= 4 && PASSINDEX <= 6) {
        vec4 mirrors = mirrorsNow();
        if (unseen(q, mirrors)) { return vec4(0.0); }
        q = fold(q, mirrors);
        if (PASSINDEX == 4) { return moveAether(q, mirrors); }
        if (PASSINDEX == 5) { return pullEcho(q); }
        return vec4(relief > 0.001 ? groundLevel(q) : 0.0, 0.0, 0.0, 1.0);
    }
    return picture();
}
