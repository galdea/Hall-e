// Utilidades comunes de las páginas de Planit y Console (ronda 8): reloj de escena y botón magnético,
// siguiendo los patrones del sitio de Imba Context.
export const $ = (s, r = document) => r.querySelector(s)
export const all = (s, r = document) => [...r.querySelectorAll(s)]
const mq = matchMedia('(prefers-reduced-motion: reduce)')
export const quieto = () => mq.matches || new URLSearchParams(location.search).get('movimiento') === 'reducido'
document.documentElement.toggleAttribute('data-quieto', quieto())

// Una escena corre solo mientras está en pantalla, la pestaña visible y el movimiento permitido.
// `corre(pausa)` es un bucle asíncrono; `pausa(ms)` lanza cuando la escena debe detenerse.
export function escena(root, corre, reposo) {
  let dentro = false, turno = 0, activa = false
  const sync = async () => {
    const play = dentro && !document.hidden && !quieto()
    root.classList.toggle('playing', play)
    if (quieto()) return reposo()
    if (play === activa) return
    activa = play
    const mio = ++turno
    if (!play) return
    const pausa = (ms) => new Promise((ok, no) => setTimeout(() => (mio === turno ? ok() : no('alto')), ms))
    try {
      for (;;) await corre(pausa)
    } catch (e) {
      if (e !== 'alto') throw e
    }
  }
  new IntersectionObserver(([e]) => ((dentro = e.isIntersecting), sync()), { threshold: 0.2 }).observe(root)
  document.addEventListener('visibilitychange', sync)
  mq.addEventListener('change', sync)
}

// Botón de conversión magnético, solo con puntero fino.
if (matchMedia('(pointer: fine)').matches && !quieto()) {
  for (const cta of all('.cta')) {
    cta.addEventListener('pointermove', (e) => {
      const r = cta.getBoundingClientRect()
      cta.style.setProperty('--mx', ((e.clientX - r.left) / r.width - 0.5) * 10 + 'px')
      cta.style.setProperty('--my', ((e.clientY - r.top) / r.height - 0.5) * 6 + 'px')
    })
    cta.addEventListener('pointerleave', () => (cta.style.removeProperty('--mx'), cta.style.removeProperty('--my')))
  }
}

// Control segmentado con píldora deslizante, como los de Imba Context. Devuelve `elige(i)`.
export function segmentado(grupo, alElegir) {
  const botones = all('button', grupo), pill = $('.pill', grupo)
  let actual = 0
  const pinta = (i) => {
    actual = i
    botones.forEach((b, j) => b.setAttribute('aria-pressed', j === i))
    pill.style.width = botones[i].offsetWidth + 'px'
    pill.style.transform = `translateX(${botones[i].offsetLeft}px)`
  }
  botones.forEach((b, i) => b.addEventListener('click', () => (pinta(i), alElegir(i, true))))
  addEventListener('resize', () => pinta(actual))
  document.fonts.ready.then(() => pinta(actual))
  return (i) => (pinta(i), alElegir(i, false))
}
