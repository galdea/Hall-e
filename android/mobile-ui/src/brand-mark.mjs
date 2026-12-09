// IMBA Context mark: the single geometry source for the in-app glyph, the Android launcher vectors
// (tools/build-icons.mjs) and the exploration sheet. 48-unit grid, centre (24,24).
//
// Chosen direction, "Apertura": three arc fragments with round ends close around a record point. It
// borrows IMBA Console's restraint (one heavy round-capped stroke, rounded terminals, no decoration)
// without its I+C monogram. The gaps keep it reading as an aperture, not a ring or a target.
const C = 24;
const round = n => Math.round(n * 1000) / 1000;
const polar = (r, deg) => [round(C + r * Math.cos(deg * Math.PI / 180)), round(C + r * Math.sin(deg * Math.PI / 180))];

export const APERTURE = Object.freeze({
  radius: 15.5,
  stroke: 5,
  dot: 6,
  // Three fragments of 92° with 28° gaps; the first gap sits at the top-right.
  arcs: [0, 1, 2].map(i => [-62 + 120 * i, 30 + 120 * i]),
});

/** SVG path data of one arc fragment, clockwise. */
export function arcPath(r, [from, to]) {
  const [x1, y1] = polar(r, from), [x2, y2] = polar(r, to);
  return `M${x1} ${y1}A${r} ${r} 0 0 1 ${x2} ${y2}`;
}

export const markArcs = (spec = APERTURE) => spec.arcs.map(arc => arcPath(spec.radius, arc));

/**
 * The glyph as an inline SVG string. `ring` and `dot` are CSS colours (currentColor by default), so the
 * same glyph serves idle (accent dot) and recording (red dot) without a second drawing.
 */
export function markSvg({ size = 48, ring = 'currentColor', dot = 'currentColor', title = '', className = 'ic-mark-svg' } = {}) {
  const label = title ? `role="img" aria-label="${title}"` : 'aria-hidden="true" focusable="false"';
  const arcs = markArcs().map(d => `<path d="${d}"/>`).join('');
  return `<svg class="${className}" ${label} width="${size}" height="${size}" viewBox="0 0 48 48" xmlns="http://www.w3.org/2000/svg">` +
    `<g class="mark-ring" fill="none" stroke="${ring}" stroke-width="${APERTURE.stroke}" stroke-linecap="round">${arcs}</g>` +
    `<circle class="mark-dot" cx="24" cy="24" r="${APERTURE.dot}" fill="${dot}"/></svg>`;
}

// Directions explored and not chosen, kept for the rationale sheet (docs/design/imba-context-mobile).
export const ALTERNATIVES = {
  capas: {
    name: 'Capas',
    note: 'Tres fragmentos de contexto que se alinean hacia el punto. Buena lectura grande; a 16 px se confunde con un menú (≡).',
    svg: (ring = '#F4F4F6', dot = '#34D399') => `<svg viewBox="0 0 48 48" xmlns="http://www.w3.org/2000/svg"><g stroke="${ring}" stroke-width="5" stroke-linecap="round"><path d="M8 13H28"/><path d="M8 24H22"/><path d="M8 35H28"/></g><circle cx="35" cy="24" r="6" fill="${dot}"/></svg>`,
  },
  encuadre: {
    name: 'Encuadre',
    note: 'Cuatro esquinas de visor alrededor del punto. Se lee como «cámara/escáner», no como reunión; y se parece a íconos de captura de pantalla del sistema.',
    svg: (ring = '#F4F4F6', dot = '#34D399') => `<svg viewBox="0 0 48 48" xmlns="http://www.w3.org/2000/svg"><g fill="none" stroke="${ring}" stroke-width="4.5" stroke-linecap="round" stroke-linejoin="round"><path d="M9 18V9H18"/><path d="M30 9H39V18"/><path d="M39 30V39H30"/><path d="M18 39H9V30"/></g><circle cx="24" cy="24" r="6.5" fill="${dot}"/></svg>`,
  },
};

// Brand colours for the launcher (IMBA Console's slate canvas with its phosphor accent).
export const LAUNCHER = Object.freeze({ background: '#1B1D28', ring: '#F4F4F6', dot: '#34D399' });
