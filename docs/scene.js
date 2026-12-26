// The view from inside a violin, looking from the tail towards the neck.
// Units are about 10 cm. x runs across, y runs from back to front and z runs along the body.
// Light enters through the f-holes and its strength follows the simulated Spotify level.

const ROOM = `
uniform vec2 uRes, uCentre, uSlope;
uniform float uZoom, uTime, uLevel, uGain, uShade, uPulse;
uniform vec3 uEye, uTint;
uniform sampler2D uMask;

vec2 holes(vec2 p) {
  return texture2D(uMask, vec2(abs(p.x) / 0.8, (2.15 - p.y) / 1.05)).rg;
}
`;

const FULL = `
attribute vec2 aPos;
void main() { gl_Position = vec4(aPos, 0.0, 1.0); }
`;

const BODY = `
precision highp float;
${ROOM}
const vec2 POST = vec2(0.2, 1.5);

float halfWidth(float z) {
  float t = abs(z / 1.775 - 1.0);
  float t2 = t * t;
  float cap = sqrt(max(0.0, 1.0 - t2 * t2 * t2));
  float n = (z - 1.95) / 0.55;
  return cap * (1.02 - 0.48 * exp(-n * n) - 0.22 * smoothstep(1.9, 3.0, z));
}
float plateHeight(float x, float w) {
  float u = x / max(w, 0.05);
  return 0.44 + 0.11 * max(0.0, 1.0 - u * u) * min(1.0, w * 1.6);
}
float postAt(vec3 p) { return length(p.xz - POST) - 0.042; }
float barAt(vec3 p) {
  vec3 q = vec3(abs(p.x + 0.16) - 0.022, 0.47 - p.y, abs(p.z - 1.75) - 1.1);
  return length(max(q, vec3(0.0)));
}
float map(vec3 p) {
  float w = halfWidth(p.z);
  float wall = (w - abs(p.x)) * 0.72;
  float plate = (plateHeight(p.x, w) - abs(p.y)) * 0.9;
  float block = length(max(vec2(abs(p.x) - 0.28, 3.3 - p.z), vec2(0.0)));
  return min(min(min(wall, plate), block), min(postAt(p), barAt(p)));
}
vec3 normalAt(vec3 p) {
  vec2 e = vec2(1.0, -1.0) * 0.002;
  return normalize(e.xyy * map(p + e.xyy) + e.yyx * map(p + e.yyx) +
                   e.yxy * map(p + e.yxy) + e.xxx * map(p + e.xxx));
}
float fill(vec3 p, vec3 n, vec3 lamp) {
  vec3 v = lamp - p;
  float r = max(dot(v, v), 0.0004);
  return max(dot(n, v) / sqrt(r) * 0.7 + 0.3, 0.0) / (1.0 + 9.0 * r);
}

void main() {
  vec2 uv = (gl_FragCoord.xy - uCentre) / uRes.y * uZoom;
  vec3 ro = uEye;
  vec3 rd = normalize(vec3(uv, 1.0));
  float t = 0.0;
  for (int i = 0; i < 64; i++) {
    float d = map(ro + rd * t);
    if (d < 0.0012 || t > 4.5) break;
    t += d;
  }
  vec3 p = ro + rd * t;
  vec3 n = normalAt(p);
  float w = halfWidth(p.z);
  float away = length(p.xz - POST);
  bool isPost = postAt(p) < 0.006;
  bool isPlate = !isPost && abs(n.y) > 0.45;
  bool isLid = isPlate && n.y < 0.0;
  float detail = 1.0 - smoothstep(0.7, 2.6, t);

  vec3 wood;
  if (isPost) {
    wood = vec3(0.78, 0.50, 0.25) * (0.92 + 0.08 * sin((p.x - POST.x) * 420.0) * detail);
  } else if (isLid) {
    wood = vec3(0.55, 0.29, 0.12) * (1.0 + 0.13 * detail * sin(p.x * 190.0 + sin(p.z * 3.0) * 1.5));
  } else if (isPlate) {
    float flame = sin(p.z * 34.0 + sin(p.x * 9.0) * 1.3 + sin(p.x * 23.0 + p.z * 4.0) * 0.6);
    wood = vec3(0.50, 0.22, 0.085) * (0.9 + 0.2 * flame * detail);
    wood *= 0.6 + 0.4 * smoothstep(0.0, 0.006, abs(p.x));
  } else {
    float flame = sin(p.z * 46.0 + sin(p.y * 7.0) * 0.9 + sin(p.z * 9.0) * 1.4);
    wood = vec3(0.52, 0.23, 0.09) * (0.9 + 0.2 * flame * detail);
    float lining = abs(p.y) - 0.365;
    wood *= lining > 0.0 ? 1.3 : 1.0;
    wood *= 0.5 + 0.5 * smoothstep(0.0, 0.008, abs(lining));
  }

  vec3 sunColour = mix(vec3(1.0, 0.73, 0.39), vec3(1.0, 0.55, 0.33), 0.5 + 0.5 * sin(uTime * 0.09));
  float power = uGain * (0.8 + 0.2 * uLevel);
  vec3 toSun = normalize(vec3(uSlope.x, 1.0, uSlope.y));
  vec2 landed = holes(p.xz + uSlope * (0.52 - p.y));
  float sun = mix(landed.x, landed.y, 0.3) * max(dot(n, toSun), 0.0);
  float sky = fill(p, n, vec3(-0.38, 0.45, 1.62)) + fill(p, n, vec3(0.38, 0.45, 1.62));
  float bounce = fill(p, n, vec3(0.48, 0.12, 1.6));

  float gap = max(plateHeight(p.x, w) - abs(p.y), w - abs(p.x));
  float shut = isPost ? smoothstep(0.0, 0.12, plateHeight(p.x, w) - abs(p.y)) : smoothstep(0.0, 0.17, gap);
  shut = 0.4 + 0.6 * shut;
  if (!isPost) shut *= 0.5 + 0.5 * smoothstep(0.03, 0.2, away);

  vec3 col = wood * shut * (vec3(0.075, 0.031, 0.02) + sunColour * power * (sun * 5.0 + sky * 0.62 + bounce * 0.42));

  float live = step(0.0001, uPulse) * step(uPulse, 0.9999);
  if (isPost) {
    float rim = max(-n.x, 0.0);
    col += wood * sunColour * power * rim * rim * 0.42;
    float band = (p.y - (0.6 - 1.2 * uPulse)) * 8.0;
    col += uTint * exp(-band * band) * 1.5 * live;
  } else if (isPlate) {
    float ring = (away - uPulse * 1.5) * 11.0;
    col += uTint * wood * exp(-ring * ring) * (1.0 - uPulse) * 1.7 * live;
  }
  if (isLid) {
    vec2 open = holes(p.xz);
    col = mix(col, sunColour * (0.35 + power * 3.6), open.x);
    col += sunColour * power * open.y * (1.0 - open.x) * 0.2;
  }

  float noise = fract(52.9829189 * fract(dot(gl_FragCoord.xy, vec2(0.06711056, 0.00583715))));
  float from = max(0.0, (0.95 - ro.z) / rd.z);
  float to = min(t, (2.25 - ro.z) / rd.z);
  if (to > from) {
    float stride = (to - from) / 30.0;
    float haze = 0.0;
    for (int i = 0; i < 30; i++) {
      vec3 s = ro + rd * (from + (float(i) + noise) * stride);
      float dust = 0.66 + 0.34 * sin(s.x * 9.0 + uTime * 0.35 + s.y * 5.0 + sin(s.z * 7.0 - uTime * 0.2) * 1.7);
      haze += holes(s.xz + uSlope * (0.52 - s.y)).y * dust;
    }
    col += sunColour * power * haze * stride * 2.5;
  }

  col *= uShade;
  col = 1.0 - exp(-col * 1.55);
  col = pow(col, vec3(0.4545)) + (noise - 0.5) / 255.0;
  gl_FragColor = vec4(col, 1.0);
}
`;

const MOTES = `
precision highp float;
attribute vec4 aSeed;
varying float vLit;
${ROOM}
void main() {
  vec3 p = vec3(mix(-0.5, 0.5, fract(aSeed.x + uTime * 0.008 * (aSeed.w - 0.5))),
                mix(-0.42, 0.5, fract(aSeed.y - uTime * 0.009 * (0.4 + aSeed.w))),
                mix(1.0, 2.1, aSeed.z));
  p.x += 0.02 * sin(uTime * 0.4 + aSeed.w * 40.0);
  float depth = p.z - uEye.z;
  vec2 at = (p.xy - uEye.xy) / depth / uZoom * uRes.y + uCentre;
  gl_Position = vec4(at / uRes * 2.0 - 1.0, 0.0, 1.0);
  gl_PointSize = clamp(uRes.y * 0.0044 / depth * (0.5 + aSeed.w), 1.0, 7.0);
  vLit = holes(p.xz + uSlope * (0.52 - p.y)).g * uGain * (0.45 + 0.55 * uLevel) * uShade;
}
`;

const MOTE = `
precision mediump float;
varying float vLit;
void main() {
  float r = length(gl_PointCoord - 0.5);
  gl_FragColor = vec4(vec3(1.0, 0.82, 0.52) * vLit * (1.0 - smoothstep(0.0, 0.5, r)), 1.0);
}
`;

const UNIFORMS = ['uRes', 'uCentre', 'uSlope', 'uZoom', 'uTime', 'uLevel', 'uGain', 'uShade', 'uPulse', 'uEye', 'uTint', 'uMask'];
const QUALITY_KEY = 'soundpost-scene-quality';
const QUALITIES = [0.5, 0.75, 1, 1.5];

function program(gl, vertex, fragment) {
  const result = gl.createProgram();
  for (const [type, source] of [[gl.VERTEX_SHADER, vertex], [gl.FRAGMENT_SHADER, fragment]]) {
    const shader = gl.createShader(type);
    gl.shaderSource(shader, source);
    gl.compileShader(shader);
    if (!gl.getShaderParameter(shader, gl.COMPILE_STATUS)) throw new Error(gl.getShaderInfoLog(shader) || 'shader');
    gl.attachShader(result, shader);
  }
  gl.linkProgram(result);
  if (!gl.getProgramParameter(result, gl.LINK_STATUS)) throw new Error(gl.getProgramInfoLog(result) || 'program');
  const at = {};
  for (const name of UNIFORMS) at[name] = gl.getUniformLocation(result, name);
  return { handle: result, at };
}

function cubic(a, b, c, d, t) {
  const s = 1 - t;
  return s * s * s * a + 3 * s * s * t * b + 3 * s * t * t * c + t * t * t * d;
}

// Red holds a sharp f-hole, green holds a soft one for haze and shadows.
function holeMask() {
  const width = 512, height = 1024;
  const curves = [
    [[0.24, 2.03], [0.25, 2.12], [0.355, 2.12], [0.36, 1.95]],
    [[0.36, 1.95], [0.37, 1.8], [0.39, 1.44], [0.4, 1.29]],
    [[0.4, 1.29], [0.405, 1.12], [0.51, 1.12], [0.52, 1.215]]
  ];
  const widths = [[0.011, 0.022], [0.022, 0.024], [0.024, 0.012]];
  const outline = new Path2D();
  const dot = (u, v, r) => {
    const x = u / 0.8 * width, y = (2.15 - v) / 1.05 * height;
    const rx = r / 0.8 * width, ry = r / 1.05 * height;
    outline.moveTo(x + rx, y);
    outline.ellipse(x, y, rx, ry, 0, 0, Math.PI * 2);
  };
  curves.forEach((c, index) => {
    for (let i = 0; i <= 160; i++) {
      const t = i / 160;
      const [a, b] = widths[index];
      const swell = index === 1 ? 0.013 * Math.sin(Math.PI * t) : 0;
      dot(cubic(c[0][0], c[1][0], c[2][0], c[3][0], t), cubic(c[0][1], c[1][1], c[2][1], c[3][1], t), a + (b - a) * t + swell);
    }
  });
  dot(0.24, 2.02, 0.034);
  dot(0.52, 1.225, 0.046);

  const layer = soft => {
    const canvas = document.createElement('canvas');
    canvas.width = width;
    canvas.height = height;
    const ink = canvas.getContext('2d', { willReadFrequently: true });
    ink.fillStyle = '#fff';
    if (soft) {
      ink.shadowColor = '#fff';
      ink.shadowBlur = 34;
      ink.shadowOffsetX = 2000;
      ink.translate(-2000, 0);
    }
    ink.fill(outline);
    return ink.getImageData(0, 0, width, height).data;
  };
  const sharp = layer(false), soft = layer(true);
  const pixels = new Uint8Array(width * height * 4);
  for (let y = 1; y < height - 1; y++) {
    for (let x = 1; x < width - 1; x++) {
      const i = (y * width + x) * 4;
      pixels[i] = sharp[i + 3];
      pixels[i + 1] = soft[i + 3];
      pixels[i + 3] = 255;
    }
  }
  return { width, height, pixels };
}

export function createScene(canvas, onLost) {
  const gl = canvas.getContext('webgl', { alpha: false, antialias: false, depth: false, powerPreference: 'high-performance' });
  if (!gl) throw new Error('WebGL unavailable');
  const body = program(gl, FULL, BODY);
  const motes = gl.getParameter(gl.MAX_VERTEX_TEXTURE_IMAGE_UNITS) > 0 ? program(gl, MOTES, MOTE) : null;

  const quad = gl.createBuffer();
  gl.bindBuffer(gl.ARRAY_BUFFER, quad);
  gl.bufferData(gl.ARRAY_BUFFER, new Float32Array([-1, -1, 3, -1, -1, 3]), gl.STATIC_DRAW);
  const count = 700;
  const seeds = gl.createBuffer();
  gl.bindBuffer(gl.ARRAY_BUFFER, seeds);
  gl.bufferData(gl.ARRAY_BUFFER, Float32Array.from({ length: count * 4 }, Math.random), gl.STATIC_DRAW);

  const mask = holeMask();
  gl.bindTexture(gl.TEXTURE_2D, gl.createTexture());
  gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, mask.width, mask.height, 0, gl.RGBA, gl.UNSIGNED_BYTE, mask.pixels);
  for (const [key, value] of [[gl.TEXTURE_MIN_FILTER, gl.LINEAR], [gl.TEXTURE_MAG_FILTER, gl.LINEAR],
                              [gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE], [gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE]]) {
    gl.texParameteri(gl.TEXTURE_2D, key, value);
  }
  gl.blendFunc(gl.ONE, gl.ONE);
  canvas.addEventListener('webglcontextlost', event => { event.preventDefault(); onLost(); });

  let quality = 2;
  try {
    const saved = Number(localStorage.getItem(QUALITY_KEY) ?? 2);
    if (QUALITIES[saved]) quality = saved;
  } catch {}
  let slow = 0, steady = 0, failedAt = Infinity;
  const setQuality = next => {
    quality = next;
    slow = steady = 0;
    try { localStorage.setItem(QUALITY_KEY, String(next)); } catch {}
  };

  // Lower detail after sustained lag, then try more detail after a steady spell.
  function pace(frameMs) {
    if (frameMs > 200) return;
    if (frameMs > 27) { slow += frameMs; steady = 0; } else { steady += frameMs; slow = Math.max(0, slow - frameMs); }
    if (slow > 1200 && quality > 0) {
      failedAt = quality;
      setQuality(quality - 1);
    } else if (steady > 5000 && quality + 1 < Math.min(QUALITIES.length, failedAt) &&
               QUALITIES[quality] < devicePixelRatio) {
      setQuality(quality + 1);
    }
  }

  function apply(target, view) {
    const { handle, at } = target;
    gl.useProgram(handle);
    gl.uniform2f(at.uRes, canvas.width, canvas.height);
    gl.uniform2f(at.uCentre, canvas.width * view.centre[0], canvas.height * (1 - view.centre[1]));
    gl.uniform2f(at.uSlope, -0.9 + 0.09 * Math.sin(view.time * 0.11), 0.25 + 0.05 * Math.sin(view.time * 0.073));
    gl.uniform1f(at.uZoom, view.zoom);
    gl.uniform1f(at.uTime, view.time);
    gl.uniform1f(at.uLevel, view.level);
    gl.uniform1f(at.uGain, view.gain);
    gl.uniform1f(at.uShade, view.shade);
    gl.uniform1f(at.uPulse, view.pulse);
    gl.uniform3fv(at.uEye, view.eye);
    gl.uniform3fv(at.uTint, view.tint);
    gl.uniform1i(at.uMask, 0);
  }
  function draw(target, buffer, name, size, mode, length) {
    const place = gl.getAttribLocation(target.handle, name);
    gl.bindBuffer(gl.ARRAY_BUFFER, buffer);
    gl.enableVertexAttribArray(place);
    gl.vertexAttribPointer(place, size, gl.FLOAT, false, 0, 0);
    gl.drawArrays(mode, 0, length);
  }

  return {
    pace,
    render(view) {
      if (gl.isContextLost()) return;
      const scale = Math.min(QUALITIES[quality], Math.max(1, devicePixelRatio));
      const width = Math.max(1, Math.round(canvas.clientWidth * scale));
      const height = Math.max(1, Math.round(canvas.clientHeight * scale));
      if (canvas.width !== width || canvas.height !== height) {
        canvas.width = width;
        canvas.height = height;
      }
      gl.viewport(0, 0, width, height);
      gl.disable(gl.BLEND);
      apply(body, view);
      draw(body, quad, 'aPos', 2, gl.TRIANGLES, 3);
      if (motes) {
        gl.enable(gl.BLEND);
        apply(motes, view);
        draw(motes, seeds, 'aSeed', 4, gl.POINTS, count);
      }
    }
  };
}
