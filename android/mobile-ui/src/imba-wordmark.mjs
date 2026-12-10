/* IMBA wordmark, drawn from lines.
 * Geometry (strokes, dots, timing) is the one imba.cl uses in its closing scene, normalised to the
 * logo width: x in 0..1, y in 0..0.40438. Nothing here is redrawn by hand: this file is the prototype
 * asset docs/design/grafito/prototype/assets/imba-wordmark.js, unwrapped from its IIFE into an ES
 * module so the bundler can inline it (the WebView CSP allows no second script file).
 *
 *   import { mount } from "./imba-wordmark.mjs"
 *   const wm = mount(svgElement, { leads: true })
 *   wm.play("full")   // draw once and stay drawn
 *   wm.play("loop")   // draw, hold, undraw, hold … until told otherwise
 *   wm.play("empty")  // undraw and stay empty
 *   wm.set(0..1)      // jump to a progress value, no animation
 *   wm.destroy()      // cancel the frame loop and empty the svg
 *
 * Colours come from CSS: strokes use `currentColor`; dots use `--wm-dot` (falls back to currentColor);
 * the rising lead lines use `--wm-lead` (falls back to currentColor). prefers-reduced-motion is honoured
 * inside the frame loop: the mark jumps to its end state and stops.
 */
export const STROKES = [[[.07917,.31303],[.07915,.21557],[.07826,.20876],[.07582,.20559],[.07186,.20401],[.04805,.2029],[.04458,.20096],[.04299,.19717],[.04263,.07065]],[[.04263,.33618],[.04263,.24361]],[[.36175,.09135],[.35098,.10884],[.27347,.2475],[.26909,.25243],[.26534,.25397],[.26153,.25347],[.25824,.25103],[.25113,.23957],[.18018,.10313],[.17747,.09978],[.17206,.09631],[.16824,.09545],[.16654,.09593],[.16515,.0971],[.1636,.10094],[.16322,.10807],[.16322,.33739]],[[.19854,.33496],[.19973,.32556],[.19976,.21681]],[[.21559,.09135],[.2584,.16885],[.26524,.18067],[.26918,.18636]],[[.2838,.30694],[.3923,.10813],[.39877,.09883],[.40427,.09509],[.40806,.09428],[.40973,.0948],[.41201,.09778],[.41289,.10462],[.41291,.33618]],[[.37759,.31303],[.37759,.21681]],[[.65652,.14373],[.65728,.13439],[.65679,.1275],[.65469,.11372],[.65155,.10524],[.64564,.09547],[.63968,.08833],[.6323,.08271],[.6244,.07819],[.61589,.07512],[.5959,.07028],[.5674,.06827],[.50882,.06835],[.50226,.06988],[.49922,.07264],[.49765,.07667],[.49696,.08615],[.49696,.31835],[.49817,.33496]],[[.57004,.22046],[.59193,.22072],[.60554,.2233],[.60985,.22468],[.61389,.22674],[.61764,.22948],[.62276,.23448],[.62541,.23826],[.62814,.24447],[.6302,.25095],[.63081,.25559],[.63065,.27253],[.62914,.27923],[.62654,.28549],[.62277,.29111],[.61752,.29533],[.60928,.29902],[.60259,.30057],[.58363,.30204],[.54456,.30199],[.5379,.30066],[.53619,.29951],[.53412,.29596],[.5335,.28651],[.53351,.11537],[.53373,.1106],[.535,.10656],[.53818,.10426],[.54268,.10361],[.58174,.10359],[.5933,.1052],[.5998,.10722],[.60385,.10924],[.60942,.11323],[.61251,.11656],[.61492,.1204],[.61749,.12667],[.61873,.13348],[.61923,.14264],[.61848,.14947],[.61632,.15591]],[[.56882,.18514],[.60063,.18522],[.61445,.18733],[.62535,.19059],[.63371,.19406],[.64136,.19924],[.64844,.20544],[.65268,.21098],[.65725,.21888],[.66178,.22925],[.66358,.23585],[.66582,.25207],[.66623,.26168],[.66579,.26884],[.66342,.28501],[.66173,.29166],[.65838,.30007],[.65395,.30803],[.64855,.31559],[.64364,.32076],[.63809,.32506],[.63219,.32857],[.62399,.33243],[.61541,.33537],[.60145,.33716],[.55013,.33744],[.53837,.33861]],[[.73447,.33618],[.82552,.09003],[.82845,.08397],[.83142,.08079],[.83518,.07925],[.83909,.07993],[.84226,.08254],[.84433,.08635],[.88672,.21559]],[[.77954,.31547],[.79209,.27663],[.8304,.1653],[.83435,.15225]],[[.91839,.31547],[.91479,.30232],[.90959,.28747],[.90718,.28406],[.90352,.2821],[.89656,.28139],[.82582,.28136]],[[.838,.24604],[.84984,.24486],[.91142,.24485],[.92094,.24567],[.92723,.24784],[.93012,.25099],[.93205,.25504],[.95943,.32995],[.96224,.33618]],[[.8782,.09501],[.91717,.21559]]];
export const DOTS = [[.07925,.13333],[.64932,.16758],[.07973,.33823],[.77168,.33826],[.37736,.33955]];
const W = 1000;            // logo width in viewBox units
const TOP = 30, BOTTOM = 372; // tight box around the letters
const STROKE = 0.02 * W;   // same ratio as the site
const LEAD_STROKE = 3.2;
const CORNER = 13;
const NS = 'http://www.w3.org/2000/svg';

const smooth = (a, b, x) => { const t = Math.min(1, Math.max(0, (x - a) / (b - a))); return t * t * (3 - 2 * t); };
const dist = (a, b) => Math.hypot(a[0] - b[0], a[1] - b[1]);
const lerp = (a, b, t) => [a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t];
const f = n => n.toFixed(2);

// Polyline to a path with softened corners (quadratic through each vertex), like the site does.
function pathOf(pts) {
  if (pts.length < 3) return 'M' + pts.map(p => f(p[0]) + ' ' + f(p[1])).join('L');
  let d = 'M' + f(pts[0][0]) + ' ' + f(pts[0][1]);
  for (let i = 1; i < pts.length - 1; i++) {
    const a = pts[i - 1], o = pts[i], b = pts[i + 1];
    const la = dist(o, a), lb = dist(b, o);
    const r = Math.min(CORNER, la * .45, lb * .45);
    if (r < .5) { d += 'L' + f(o[0]) + ' ' + f(o[1]); continue; }
    const p = lerp(o, a, r / la), q = lerp(o, b, r / lb);
    d += 'L' + f(p[0]) + ' ' + f(p[1]) + 'Q' + f(o[0]) + ' ' + f(o[1]) + ' ' + f(q[0]) + ' ' + f(q[1]);
  }
  const last = pts[pts.length - 1];
  return d + 'L' + f(last[0]) + ' ' + f(last[1]);
}
const lengthOf = pts => pts.reduce((t, p, i) => i ? t + dist(p, pts[i - 1]) : 0, 0);

export function mount(svg, opts) {
  opts = opts || {};
  const leads = opts.leads !== false;
  const ground = leads ? BOTTOM + (opts.leadDepth || 150) : BOTTOM;
  svg.setAttribute('viewBox', `0 ${TOP} ${W} ${ground - TOP}`);
  svg.setAttribute('fill', 'none');
  svg.setAttribute('shape-rendering', 'geometricPrecision');
  if (!svg.getAttribute('role')) { svg.setAttribute('role', 'img'); svg.setAttribute('aria-label', 'IMBA'); }
  svg.textContent = '';
  const make = (tag, attrs) => { const el = document.createElementNS(NS, tag); for (const k in attrs) el.setAttribute(k, attrs[k]); svg.appendChild(el); return el; };
  const dash = { 'stroke-linecap': 'round', 'stroke-linejoin': 'round', pathLength: '1', 'stroke-dasharray': '1 2' };

  const strokes = STROKES.map((raw, i) => {
    // every stroke starts at its lower end, so it grows upward out of its lead line
    const pts = (raw[0][1] < raw[raw.length - 1][1] ? raw.slice().reverse() : raw).map(p => [p[0] * W, p[1] * W]);
    const start = pts[0];
    const leadLen = leads ? ground - start[1] : 0;
    const total = leadLen + lengthOf(pts);
    const leadEl = leads ? make('path', Object.assign({ d: `M${f(start[0])} ${f(ground)}L${f(start[0])} ${f(start[1])}`, stroke: 'var(--wm-lead, currentColor)', 'stroke-width': LEAD_STROKE, class: 'wm-lead' }, dash)) : null;
    return { leadEl, leadFrac: leadLen / total, delay: i / STROKES.length * .58, pts };
  });
  for (const s of strokes) s.el = make('path', Object.assign({ d: pathOf(s.pts), stroke: 'currentColor', 'stroke-width': STROKE, class: 'wm-stroke' }, dash));
  const dots = DOTS.map(([x, y]) => ({ delay: .6 + x * .32, el: make('circle', { cx: f(x * W), cy: f(y * W), r: STROKE / 2, fill: 'var(--wm-dot, currentColor)', class: 'wm-dot' }) }));
  for (const d of dots) { d.el.style.transformBox = 'fill-box'; d.el.style.transformOrigin = 'center'; }

  function set(e) {
    for (const s of strokes) {
      const n = smooth(s.delay, s.delay + .42, e);
      const lead = s.leadFrac > 0 ? Math.min(1, n / s.leadFrac) : 1;
      const letter = s.leadFrac < 1 ? Math.max(0, (n - s.leadFrac) / (1 - s.leadFrac)) : n;
      if (s.leadEl) {
        s.leadEl.setAttribute('stroke-dashoffset', (1 - lead).toFixed(4));
        s.leadEl.style.opacity = lead > .001 ? String(1 - smooth(.9, 1, n)) : '0';
      }
      s.el.setAttribute('stroke-dashoffset', (1 - letter).toFixed(4));
      s.el.style.opacity = letter > .001 ? '1' : '0';
    }
    for (const d of dots) d.el.style.transform = `scale(${smooth(d.delay, d.delay + .08, e).toFixed(3)})`;
    api.progress = e;
  }

  const T = Object.assign({ draw: 2600, hold: 1500, undraw: 1700, rest: 350 }, opts.timing || {});
  const reduced = window.matchMedia && window.matchMedia('(prefers-reduced-motion: reduce)');
  let mode = 'full', raf = 0, last = 0, phase = 'draw', wait = 0;

  function frame(now) {
    raf = 0;
    const dt = Math.min(50, now - (last || now)); last = now;
    let e = api.progress;
    if (reduced && reduced.matches) { set(mode === 'empty' ? 0 : 1); return; }
    if (mode === 'full') { e = Math.min(1, e + dt / T.draw); set(e); if (e < 1) tick(); return; }
    if (mode === 'empty') { e = Math.max(0, e - dt / T.undraw); set(e); if (e > 0) tick(); return; }
    // loop
    if (phase === 'draw') { e = Math.min(1, e + dt / T.draw); if (e >= 1) { phase = 'hold'; wait = T.hold; } }
    else if (phase === 'hold') { wait -= dt; if (wait <= 0) phase = 'undraw'; }
    else if (phase === 'undraw') { e = Math.max(0, e - dt / T.undraw); if (e <= 0) { phase = 'rest'; wait = T.rest; } }
    else { wait -= dt; if (wait <= 0) phase = 'draw'; }
    set(e); tick();
  }
  function tick() { if (!raf) raf = requestAnimationFrame(frame); }

  const api = {
    progress: 1,
    set(e) { if (raf) cancelAnimationFrame(raf); raf = 0; last = 0; set(e); },
    play(next) {
      mode = next; last = 0;
      if (next === 'loop') phase = api.progress > .5 ? 'undraw' : 'draw';
      tick();
    },
    get mode() { return mode; },
    get phase() { return mode === 'loop' ? phase : mode; },
    destroy() { if (raf) cancelAnimationFrame(raf); raf = 0; svg.textContent = ''; },
  };
  set(opts.start == null ? 1 : opts.start);
  return api;
}

