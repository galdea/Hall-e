import { mount } from './wordmark.mjs'
import { $, all, escena } from './comun.mjs'
// El ciclo de la familia: el logotipo IMBA se dibuja una vez por producto, con su color, mientras
// avanza la barra del producto que tiene el turno.
const TONO = { context: '#85bbff', planit: '#ffd58c', console: '#a6f0c0' }
const sec = $('#ciclo')
if (sec) {
  const svg = $('#marca'), items = all('.tres li')
  const wm = mount(svg, { leads: false, start: 1, timing: { draw: 1500, hold: 99999, undraw: 620, rest: 0 } })
  svg.parentElement.classList.add('ready')
  const pon = (i) => {
    items.forEach((li, j) => li.classList.toggle('activo', j === i))
    sec.style.setProperty('--tono', TONO[items[i].dataset.k])
  }
  escena(sec, async (pausa) => {
    sec.classList.remove('fijo')
    for (let i = 0; i < 3; i++) {
      pon(i)
      wm.play('full')
      await pausa(3150)
      wm.play('empty')
      await pausa(650)
    }
  }, () => {
    sec.classList.add('fijo')
    wm.set(1)
  })
}
