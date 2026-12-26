const $ = selector => document.querySelector(selector);
const clamp = (value, low, high) => Math.min(high, Math.max(low, value));
const ease = x => x * x * (3 - 2 * x);
const decibels = gain => -20 * Math.log10(Math.max(gain, 0.001));

const reducedMotion = matchMedia('(prefers-reduced-motion: reduce)');
let paused = reducedMotion.matches;

// Simulated mixer. Each app has one dip and Spotify follows the lowest level.
class Dip {
  shape = null;
  level(now) {
    if (!this.shape) return 1;
    const { start, from, target, attack, hold, release } = this.shape;
    let age = Math.max(0, now - start);
    if (age < attack) return from + (target - from) * ease(age / attack);
    age -= attack;
    if (age < hold) return target;
    age -= hold;
    if (age < release) return target + (1 - target) * ease(age / release);
    this.shape = null;
    return 1;
  }
  ask(now, { db, attack, hold, release }) {
    this.shape = { start: now, from: this.level(now), target: 10 ** (-db / 20), attack, hold, release };
  }
  end(now) {
    const target = this.level(now);
    if (target < 1) this.shape = { start: now, from: target, target, attack: 0, hold: 0, release: 300 };
  }
}

const apps = [
  { id: 'dictation', name: 'Dictation', color: '#ffb950', tint: [1, 0.48, 0.1], request: { db: 8, attack: 120, hold: 2600, release: 1300 } },
  { id: 'timer', name: 'Timer', color: '#7fe0c8', tint: [0.2, 0.9, 0.68], request: { db: 3, attack: 60, hold: 900, release: 1000 } },
  { id: 'game', name: 'Game', color: '#ff9a86', tint: [1, 0.26, 0.16], request: { db: 5, attack: 20, hold: 400, release: 1500 } }
].map(app => {
  const row = $(`[data-app=${app.id}]`);
  return { ...app, dip: new Dip(), button: row.querySelector('.dip'), allow: row.querySelector('input'), lane: row.querySelector('canvas'), refused: [] };
});
const lights = { allow: $('[data-app=lights] input'), lane: $('[data-app=lights] canvas') };
const spotifyLane = $('[data-app=spotify] canvas');

const STEP = 20, KEEP = 900, SPAN = 7000;
let clock = 0, lastSample = -1;
const samples = [];

const grain = n => { const x = Math.sin(n * 127.1) * 43758.5453; return x - Math.floor(x); };
function music(ms) {
  const beat = ms / 536, whole = Math.floor(beat), part = beat - whole;
  const bar = Math.floor(whole / 4);
  const low = Math.exp(-part * 5) * (whole % 4 === 3 ? 0.62 : 1);
  const mid = clamp(0.44 + 0.22 * Math.sin(ms / 890 + bar) + 0.26 * (grain(Math.floor(ms / 60)) - 0.5), 0.06, 1);
  const offbeat = (beat * 2) % 1;
  const high = clamp(Math.exp(-offbeat * 6) * (0.45 + 0.5 * grain(whole * 2 + 3)) + 0.12 * grain(Math.floor(ms / 45) + 900), 0, 1);
  return { low, mid, high, all: clamp(0.16 + 0.44 * low + 0.32 * mid + 0.15 * high, 0, 1) };
}

function mix(now) {
  const levels = apps.map(app => app.dip.level(now));
  return { levels, gain: Math.min(...levels) };
}
function record() {
  const target = Math.floor(clock / STEP);
  for (let index = Math.max(lastSample + 1, target - KEEP); index <= target; index++) {
    const { levels, gain } = mix(index * STEP);
    samples.push({ index, levels, gain, lights: lights.allow.checked });
  }
  lastSample = target;
  if (samples.length > KEEP) samples.splice(0, samples.length - KEEP);
}

const status = $('#status'), level = $('#level');
let notice = '', noticeUntil = 0, pulseAt = -1e9, tint = apps[0].tint, touched = false;
const say = text => { if (status.textContent !== text) status.textContent = text; };

function ask(app) {
  if (!app.allow.checked) {
    app.refused.push(clock);
    if (app.refused.length > 12) app.refused.shift();
    notice = `${app.name} is waiting for you to allow it. Turn on Allow and try again.`;
    noticeUntil = clock + 6000;
  } else {
    app.dip.ask(clock, app.request);
    pulseAt = clock;
    tint = app.tint;
    notice = '';
  }
  wake();
}

function describe() {
  const active = apps.filter(app => app.dip.level(clock) < 0.985);
  const { gain } = mix(clock);
  const db = Math.round(decibels(gain));
  const reading = db ? `−${db} dB` : '0 dB';
  if (level.textContent !== reading) level.textContent = reading;
  for (const app of apps) app.button.classList.toggle('sounding', active.includes(app));
  if (notice && clock < noticeUntil) return say(notice);
  notice = '';
  if (!active.length) return say('Spotify is at full level.');
  const winner = active.reduce((a, b) => a.dip.level(clock) <= b.dip.level(clock) ? a : b);
  if (active.length === 1) return say(`${winner.name} is lowering Spotify by up to ${winner.request.db} dB.`);
  const names = active.map(app => app.name);
  say(`${names.slice(0, -1).join(', ')} and ${names.at(-1)} overlap. Spotify is following ${winner.name}.`);
}

for (const app of apps) {
  app.button.addEventListener('click', () => { touched = true; ask(app); });
  app.allow.addEventListener('change', () => {
    touched = true;
    notice = '';
    if (!app.allow.checked) app.dip.end(clock);
    wake();
  });
}
lights.allow.addEventListener('change', () => { touched = true; wake(); });

// Lanes
function surface(canvas) {
  const ratio = Math.min(devicePixelRatio || 1, 2);
  const width = canvas.clientWidth, height = canvas.clientHeight;
  if (canvas.width !== Math.round(width * ratio) || canvas.height !== Math.round(height * ratio)) {
    canvas.width = Math.round(width * ratio);
    canvas.height = Math.round(height * ratio);
  }
  const ink = canvas.getContext('2d');
  ink.setTransform(ratio, 0, 0, ratio, 0, 0);
  ink.clearRect(0, 0, width, height);
  return { ink, width, height, x: ms => width - 6 - (clock - ms) * width / SPAN };
}

function drawApp(app, number) {
  const { ink, width, height, x } = surface(app.lane);
  const top = 5, scale = (height - 9) / 8.4, step = STEP * width / SPAN + 0.7;
  ink.fillStyle = 'rgba(251,230,189,.24)';
  ink.fillRect(0, top - 1, width, 1);
  ink.fillStyle = app.color;
  for (const sample of samples) {
    const left = x(sample.index * STEP), own = sample.levels[number];
    if (left < -step || own > 0.997) continue;
    ink.globalAlpha = own <= sample.gain + 0.0001 ? 0.92 : 0.26;
    ink.fillRect(left, top, step, decibels(own) * scale);
  }
  ink.globalAlpha = 1;
  ink.strokeStyle = app.color;
  ink.lineWidth = 2;
  for (const time of app.refused) {
    const left = x(time);
    if (left < -10) continue;
    ink.beginPath();
    ink.arc(left - 4, height / 2 + 2, 6, 0, Math.PI * 2);
    ink.moveTo(left - 8, height / 2 + 6);
    ink.lineTo(left, height / 2 - 2);
    ink.stroke();
  }
}

const BANDS = [['low', '#ff9f5c'], ['mid', '#f4d58a'], ['high', '#a6e4ff']];
function drawBars(canvas, spacing, paint) {
  const view = surface(canvas);
  const first = Math.ceil((clock - SPAN) / spacing), last = Math.floor(clock / spacing);
  const oldest = samples[0]?.index ?? 0;
  for (let bar = first; bar <= last; bar++) {
    const time = bar * spacing;
    const sample = samples[Math.floor(time / STEP) - oldest];
    if (sample) paint(view, view.x(time), music(time), sample, spacing * view.width / SPAN);
  }
}
function drawLanes() {
  apps.forEach(drawApp);
  drawBars(lights.lane, 50, ({ ink, height }, left, sound, sample, room) => {
    const row = height / 3;
    BANDS.forEach(([name, color], index) => {
      ink.globalAlpha = sample.lights ? 0.25 + 0.75 * sound[name] : 0.12;
      ink.fillStyle = sample.lights ? color : '#fbe6bd';
      const tall = sample.lights ? Math.max(1, sound[name] * (row - 2)) : 1;
      ink.fillRect(left, row * index + (row - tall) / 2, Math.max(1.5, room * 0.62), tall);
    });
  });
  drawBars(spotifyLane, 60, ({ ink, height }, left, sound, sample, room) => {
    const full = sound.all * (height - 6), wide = Math.max(2, room * 0.58);
    ink.globalAlpha = 0.17;
    ink.fillStyle = '#fbe6bd';
    ink.fillRect(left, (height - full) / 2, wide, full);
    const winner = sample.gain < 0.985 ? apps[sample.levels.indexOf(sample.gain)] : null;
    ink.globalAlpha = 1;
    ink.fillStyle = winner ? winner.color : '#fbe6bd';
    ink.fillRect(left, (height - full * sample.gain) / 2, wide, full * sample.gain);
  });
}

// Violin strings between the examples
const strings = [...document.querySelectorAll('.strings li')].map((item, index) => {
  const string = { path: item.querySelector('path'), swing: 0, at: 500, start: 0, speed: 0.021 + index * 0.006 };
  const pluck = event => {
    if (paused) return;
    const box = item.getBoundingClientRect();
    string.at = clamp((event.clientX - box.left) / box.width * 1000, 80, 920);
    string.swing = 17 - index * 2;
    string.start = performance.now();
  };
  item.addEventListener('pointerenter', pluck);
  item.addEventListener('pointerdown', pluck);
  return string;
});
function drawStrings(now) {
  for (const string of strings) {
    if (!string.swing) continue;
    const age = now - string.start;
    let bend = string.swing * Math.exp(-age / 420) * Math.sin(age * string.speed * 2.2 + 0.6);
    if (age > 2600 || paused) { string.swing = 0; bend = 0; }
    string.path.setAttribute('d', `M0 20Q${string.at.toFixed(1)} ${(20 + 2 * bend).toFixed(2)} 1000 20`);
  }
}

// Scene
const holder = $('.scene');
let scene = null, glow = 1;
const pointer = { x: 0, y: 0, atX: 0, atY: 0 };
addEventListener('pointermove', event => {
  if (event.pointerType !== 'mouse') return;
  pointer.x = event.clientX / innerWidth - 0.5;
  pointer.y = event.clientY / innerHeight - 0.5;
}, { passive: true });

function view() {
  const narrow = innerWidth <= 700;
  const distance = Math.max(1, document.documentElement.scrollHeight - innerHeight);
  const travel = ease(clamp(scrollY / distance, 0, 1));
  const leaving = ease(clamp((scrollY - innerHeight * 0.12) / (innerHeight * 0.9), 0, 1));
  const age = clock - pulseAt;
  return {
    time: clock / 1000 + 9,
    level: music(clock).all,
    gain: glow,
    shade: 1 - 0.5 * leaving,
    zoom: narrow ? 2.3 : 1.75,
    centre: narrow ? [0.5, 0.62] : [0.67 - 0.09 * leaving, 0.42 + 0.06 * leaving],
    eye: [-0.06 + pointer.atX * 0.09, -0.02 - pointer.atY * 0.06, 0.34 + 0.6 * travel],
    pulse: age >= 0 && age < 1300 ? Math.max(0.001, age / 1300) : 0,
    tint
  };
}
const paint = () => {
  record();
  drawLanes();
  describe();
  scene?.render(view());
};

import('./scene.js').then(({ createScene }) => {
  scene = createScene($('#scene'), () => { scene = null; holder.classList.remove('ready'); });
  scene.render(view());
  holder.classList.add('ready');
}).catch(error => console.warn('Using the still background.', error));

// While motion is paused, a requested dip still plays out in a few quiet steps.
let last = 0, stepping = 0;
const busy = () => apps.some(app => app.dip.shape) || (notice && clock < noticeUntil);
function wake() {
  if (!paused || stepping) return;
  const step = () => {
    clock += 300;
    record();
    glow = mix(clock).gain;
    pulseAt = -1e9;
    paint();
    stepping = busy() ? setTimeout(step, 300) : 0;
  };
  step();
}
function frame(now) {
  requestAnimationFrame(frame);
  const elapsed = now - last;
  if (elapsed < 13) return;
  last = now;
  if (paused) return drawStrings(now);
  clock += Math.min(elapsed, 100);
  glow += (mix(clock).gain - glow) * Math.min(1, elapsed / 60);
  pointer.atX += (pointer.x - pointer.atX) * Math.min(1, elapsed / 420);
  pointer.atY += (pointer.y - pointer.atY) * Math.min(1, elapsed / 420);
  scene?.pace(elapsed);
  paint();
  drawStrings(now);
}
clock = SPAN;
paint();
requestAnimationFrame(frame);

let repaint = 0;
const refresh = () => {
  if (!paused || repaint) return;
  repaint = requestAnimationFrame(() => { repaint = 0; paint(); });
};
addEventListener('scroll', refresh, { passive: true });
addEventListener('resize', refresh);
setTimeout(() => { if (!paused && !touched) ask(apps[1]); }, 1900);

const motion = $('#motion');
function setPaused(value) {
  paused = value;
  clearTimeout(stepping);
  stepping = 0;
  document.documentElement.classList.toggle('still', paused);
  motion.querySelector('span').textContent = paused ? 'Play motion' : 'Pause motion';
  motion.querySelector('use').setAttribute('href', paused ? '#i-play' : '#i-pause');
  if (!paused) return;
  glow = mix(clock).gain;
  if (busy()) wake();
}
motion.addEventListener('click', () => setPaused(!paused));
reducedMotion.addEventListener('change', () => setPaused(reducedMotion.matches));
setPaused(paused);

// Help
const bubble = $('#help-bubble');
let owner = null, pinned = false, closing = 0;
function openHelp(button) {
  clearTimeout(closing);
  if (owner !== button) closeHelp();
  owner = button;
  bubble.textContent = button.dataset.help;
  bubble.hidden = false;
  button.setAttribute('aria-describedby', bubble.id);
  button.setAttribute('aria-expanded', 'true');
  placeHelp();
}
function placeHelp() {
  if (!owner) return;
  const at = owner.getBoundingClientRect(), box = bubble.getBoundingClientRect();
  const above = at.top - box.height - 9;
  bubble.style.left = `${clamp(at.left + at.width / 2 - box.width / 2, 12, Math.max(12, innerWidth - box.width - 12))}px`;
  bubble.style.top = `${above > 12 ? above : at.bottom + 9}px`;
}
function closeHelp() {
  clearTimeout(closing);
  if (!owner) return;
  owner.removeAttribute('aria-describedby');
  owner.setAttribute('aria-expanded', 'false');
  owner = null;
  pinned = false;
  bubble.hidden = true;
}
const closeSoon = () => { if (!pinned) closing = setTimeout(closeHelp, 160); };
for (const button of document.querySelectorAll('.help')) {
  button.setAttribute('aria-expanded', 'false');
  button.addEventListener('pointerenter', event => { if (event.pointerType === 'mouse') openHelp(button); });
  button.addEventListener('pointerleave', event => { if (event.pointerType === 'mouse') closeSoon(); });
  button.addEventListener('focus', () => { if (button.matches(':focus-visible')) openHelp(button); });
  button.addEventListener('blur', closeSoon);
  button.addEventListener('click', () => {
    if (owner === button && pinned) return closeHelp();
    openHelp(button);
    pinned = true;
  });
}
bubble.addEventListener('pointerenter', () => clearTimeout(closing));
bubble.addEventListener('pointerleave', closeSoon);
document.addEventListener('keydown', event => { if (event.key === 'Escape') closeHelp(); });
document.addEventListener('pointerdown', event => {
  if (owner && !bubble.contains(event.target) && !owner.contains(event.target)) closeHelp();
});
addEventListener('scroll', placeHelp, { passive: true });
addEventListener('resize', placeHelp);

// Copy buttons
for (const button of document.querySelectorAll('[data-copy]')) {
  const text = button.querySelector('span'), icon = button.querySelector('use');
  let reset = 0;
  button.addEventListener('click', async () => {
    const code = document.getElementById(button.dataset.copy);
    try {
      await navigator.clipboard.writeText(code.textContent);
      text.textContent = 'Copied';
      icon.setAttribute('href', '#i-check');
    } catch {
      getSelection().selectAllChildren(code);
      text.textContent = 'Selected, press ⌘C';
    }
    clearTimeout(reset);
    reset = setTimeout(() => { text.textContent = 'Copy'; icon.setAttribute('href', '#i-copy'); }, 2200);
  });
}
