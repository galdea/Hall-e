import { $, all, escena, quieto, segmentado } from './comun.mjs'
import './ciclo.mjs'
const PEDIDO = 'Una agenda de citas para la clínica'
const AGENTES = [
  ['Claude Code', 'claude-color', 'Calendario de citas'],
  ['Codex', 'codex-color', 'Recordatorios por correo'],
  ['Antigravity', 'antigravity-color', 'Página para pedir hora'],
  ['Grok Build', 'grok', 'Lista de pacientes'],
]
const ESTADO = { cola: 'En cola', vivo: 'En vivo', reserva: 'En espera', necesita: 'Te necesita', revisa: 'Revisando', listo: 'Listo' }
// [ms desde la aprobación, panel, estado, línea, avance %, tono de la línea]
const GUION = [
  [0, 0, 'vivo', 'Leo el proyecto', 8], [140, 1, 'vivo', 'Leo el proyecto', 8], [280, 2, 'vivo', 'Leo el proyecto', 8], [420, 3, 'vivo', 'Leo el proyecto', 8],
  [800, 0, 'vivo', 'Armo la vista semanal', 30],
  [950, 1, 'vivo', 'Reservo el archivo de la agenda', 25],
  [1100, 3, 'vivo', 'Creo la ficha del paciente', 30],
  [1300, 2, 'vivo', 'Diseño el formulario', 28],
  [1900, 0, 'vivo', 'Agrego el bloqueo de horarios', 55],
  [2100, 2, 'reserva', 'Espero: Codex reservó la agenda', 28, 'ojo'],
  [2300, 1, 'vivo', 'Escribo el recordatorio', 55],
  [2600, 3, 'vivo', 'Importo los pacientes', 60],
  [3200, 1, 'vivo', 'Libero la agenda', 75],
  [3500, 2, 'vivo', 'Conecto el formulario al calendario', 55],
  [3800, 0, 'vivo', 'Pruebo reservar una hora', 80],
  [4300, 2, 'necesita', '¿Abrimos también los sábados?', 60, 'ojo'],
  [4600, 3, 'revisa', 'Reviso la página de Antigravity', 80],
  [4900, 0, 'listo', 'Calendario listo', 100, 'ok'],
  [5400, 1, 'vivo', 'Pruebo con un paciente de ejemplo', 90],
  [6100, 2, 'permitir'],
  [6400, 2, 'vivo', 'Agrego los sábados', 85],
  [6700, 1, 'listo', 'Recordatorios listos', 100, 'ok'],
  [7200, 3, 'listo', 'Lista y revisión listas', 100, 'ok'],
  [7800, 2, 'listo', 'Página lista', 100, 'ok'],
]
const caja = $('#paneles'), pedido = $('#pedido'), aprobar = $('#aprobar'), plan = $('#plan'), bandeja = $('#bandeja'), resumen = $('#resumen'), cuenta = $('#cuenta')
const paneles = AGENTES.map(([nombre, img, tarea]) => {
  const el = document.createElement('article')
  el.className = 'sesion'
  el.innerHTML = `<header><img src="./img/${img}.svg" alt=""><b>${nombre}</b><span class="estado"></span></header><p class="tarea">${tarea}</p><div class="salida"></div><div class="decide"><span>Permitir</span><span>Rechazar</span></div><div class="avance"><i></i></div>`
  caja.append(el)
  return el
})
function estado(el, e) {
  el.dataset.e = e
  el.classList.toggle('viva', e !== 'cola')
  $('.estado', el).textContent = ESTADO[e]
}
function aplica([, i, e, linea, avance, tono]) {
  const el = paneles[i]
  if (e === 'permitir') {
    $('.decide', el).classList.remove('ver')
    bandeja.classList.remove('ver')
    return
  }
  estado(el, e)
  const s = document.createElement('span')
  s.textContent = linea
  if (tono) s.className = tono
  $('.salida', el).append(s)
  $('.avance i', el).style.setProperty('--p', avance + '%')
  if (e === 'necesita') ($('.decide', el).classList.add('ver'), bandeja.classList.add('ver'))
  const listos = paneles.filter((p) => p.dataset.e === 'listo').length
  cuenta.textContent = listos ? `${listos} de 4 agentes listos` : ''
  resumen.textContent = listos === 4 ? '6 tareas listas · 1 decisión tuya' : '4 sesiones trabajando a la vez'
}
function limpia() {
  pedido.textContent = ''
  pedido.classList.add('escribe')
  aprobar.className = 'aprobar'
  aprobar.textContent = 'Revisar y aprobar'
  plan.classList.remove('ver')
  bandeja.classList.remove('ver')
  resumen.textContent = 'Esperando tu pedido'
  cuenta.textContent = ''
  for (const el of paneles) {
    estado(el, 'cola')
    $('.salida', el).textContent = ''
    $('.decide', el).classList.remove('ver')
    $('.avance i', el).style.setProperty('--p', '0%')
  }
}
function final() {
  limpia()
  pedido.textContent = PEDIDO
  pedido.classList.remove('escribe')
  plan.classList.add('ver')
  aprobar.classList.add('hecho')
  aprobar.textContent = 'Aprobado'
  GUION.forEach(aplica)
}
async function corre(pausa) {
  limpia()
  await pausa(500)
  for (const c of PEDIDO) {
    pedido.textContent += c
    await pausa(26)
  }
  pedido.classList.remove('escribe')
  await pausa(250)
  plan.classList.add('ver')
  aprobar.classList.add('lista')
  await pausa(750)
  aprobar.classList.add('pulsa')
  await pausa(160)
  aprobar.className = 'aprobar hecho'
  aprobar.textContent = 'Aprobado'
  let antes = 0
  for (const paso of GUION) {
    await pausa(paso[0] - antes)
    antes = paso[0]
    if (paso[2] === 'permitir') {
      $('.decide span', paneles[paso[1]]).classList.add('pulsa')
      await pausa(180)
      $('.decide span', paneles[paso[1]]).classList.remove('pulsa')
    }
    aplica(paso)
  }
  await pausa(3600)
}
escena($('#consola'), corre, final)

// ---------- Una ventana, tres vistas ----------
const img = (n) => `<img src="./img/${n}.svg" alt="">`
const VISTAS = [
  ['Bandeja', `<div class="cv-cab"><b>Lo que te necesita</b><span class="cuantos">3</span></div>
<article class="fila">${img('codex-color')}<div><small>Permiso · Codex</small><p>Instalar un paquete para enviar correos</p></div><div class="botones"><span class="si">Permitir</span><span>Rechazar</span></div></article>
<article class="fila plazo">${img('antigravity-color')}<div><small>Decisión · Antigravity</small><p>¿Abrimos también los sábados?</p><em>Vence en 12 min. Si no decides, se aplica: lunes a viernes.</em></div><div class="botones"><span class="si">Sábados también</span><span>Lunes a viernes</span></div></article>
<article class="fila">${img('claude-color')}<div><small>Propuesta · Claude Code</small><p>Unir el calendario y los recordatorios en una pantalla</p></div><div class="botones"><span>Ver propuesta</span></div></article>`],
  ['Nuevo proyecto', `<div class="cv-cab"><b>¿Qué se construye?</b><span>Cifras de ejemplo</span></div>
<p class="cv-pedido">Una agenda de citas para la clínica</p>
<div class="estim">
<div>${img('claude-color')}<span>Calendario de citas</span><i>Claude Code</i><b>US$ 1,80</b></div>
<div>${img('codex-color')}<span>Recordatorios por correo</span><i>Codex</i><b>US$ 0,90</b></div>
<div>${img('antigravity-color')}<span>Página para pedir hora</span><i>Antigravity</i><b>US$ 1,40</b></div>
<div>${img('grok')}<span>Lista de pacientes y revisión</span><i>Grok Build</i><b>US$ 1,10</b></div>
</div>
<div class="total"><span>Costo estimado. Aún no se gasta nada.</span><b>US$ 5,20</b><span class="si">Revisar y aprobar</span></div>`],
  ['Reservas', `<div class="cv-cab"><b>Reservas</b><span>Un archivo, un agente a la vez</span></div>
<div class="reserva"><code>agenda/calendario</code><span class="tiene">${img('codex-color')}<b>Codex</b></span><span class="aguarda">${img('antigravity-color')}Antigravity espera</span></div>
<div class="reserva"><code>pacientes/ficha</code><span class="tiene">${img('grok')}<b>Grok Build</b></span></div>
<div class="reserva"><code>web/pedir-hora</code><span class="tiene">${img('antigravity-color')}<b>Antigravity</b></span></div>
<div class="revision">${img('grok')}<p><b>Grok Build revisa la página de Antigravity</b><small>La revisión visual la hace un modelo de otra familia.</small></p><span>Revisando</span></div>`],
]
const cvista = $('#cvista'), ctitulo = $('#ctitulo')
let manual = false, vista = -1
function muestra(i, anima) {
  vista = i
  ctitulo.textContent = VISTAS[i][0]
  cvista.innerHTML = VISTAS[i][1]
  if (!anima || quieto()) return
  ;[...cvista.children].forEach((el, n) => el.animate([{ opacity: 0, translate: '0 10px' }, { opacity: 1, translate: '0 0' }], { duration: 380, delay: n * 70, easing: 'cubic-bezier(.2,.76,.22,1)', fill: 'backwards' }))
}
const elige = segmentado($('#cvistas'), (i, clic) => {
  if (clic) manual = true
  muestra(i, true)
})
// Lo que pasa dentro de cada vista mientras se muestra sola.
const PASOS = [
  async (espera) => {
    for (const n of [0, 1]) {
      await espera(1500)
      const f = all('.fila', cvista)[n], si = $('.si', f)
      si.classList.add('pulsa')
      await espera(180)
      f.classList.add('resuelta')
      $('.botones', f).innerHTML = `<span class="hecho">${n ? 'Sábados también' : 'Permitido'}</span>`
      $('.cuantos', cvista).textContent = 2 - n
    }
    await espera(2200)
  },
  async (espera) => {
    await espera(2600)
    const si = $('.total .si', cvista)
    si.classList.add('pulsa')
    await espera(180)
    si.className = 'si hecho'
    si.textContent = 'Aprobado'
    await espera(2000)
  },
  async (espera) => {
    await espera(1900)
    const r = $('.reserva', cvista)
    $('.tiene', r).innerHTML = `${img('antigravity-color')}<b>Antigravity</b>`
    $('.aguarda', r).classList.add('fuera')
    await espera(1500)
    const e = $('.revision > span', cvista)
    e.className = 'hecho'
    e.textContent = 'Aprobada'
    await espera(2400)
  },
]
async function recorre(pausa) {
  const espera = async (ms) => {
    await pausa(ms)
    if (manual) throw 'alto'
  }
  if (manual) return pausa(3600000)
  elige((vista + 1) % VISTAS.length)
  await PASOS[vista](espera)
}
escena(cvista.closest('.workspace'), recorre, () => vista < 0 && elige(0))
muestra(0, false)
vista = -1
