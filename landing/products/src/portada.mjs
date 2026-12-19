import { mount } from './wordmark.mjs'
import { $, all, quieto } from './comun.mjs'
// Portada: el logotipo IMBA se dibuja una vez y toma el color del producto que señalas.
const TONO = { context: '#85bbff', planit: '#ffd58c', console: '#a6f0c0' }
const sec = $('#portada'), svg = $('#marca'), items = all('.tres li')
const wm = mount(svg, { leads: false, start: quieto() ? 1 : 0, timing: { draw: 1700, hold: 99999, undraw: 620, rest: 0 } })
svg.parentElement.classList.add('ready')
quieto() ? wm.set(1) : wm.play('full')
const pon = (li) => {
  items.forEach((x) => x.classList.toggle('activo', x === li))
  sec.classList.toggle('elige', !!li)
  sec.style.setProperty('--tono', li ? TONO[li.dataset.k] : '#dfe7f5')
}
for (const li of items) {
  li.addEventListener('pointerenter', () => pon(li))
  li.addEventListener('focusin', () => pon(li))
  li.addEventListener('pointerleave', () => pon(null))
  li.addEventListener('focusout', () => pon(null))
}
