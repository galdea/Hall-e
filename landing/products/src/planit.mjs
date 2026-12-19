import { $, all, escena, quieto, segmentado } from './comun.mjs'
import './ciclo.mjs'

// ---------- Mapa vivo ----------
// id: [x, y, título, responsable, fecha, estado, avance]
const NODOS = {
  a: [92, 170, 'Horarios de atención', 'Ana', 'lun 5', 'hecho', 100],
  b: [92, 430, 'Lista de pacientes', 'Tomás', 'mar 6', 'hecho', 100],
  c: [278, 110, 'Calendario de citas', 'Ana', 'mié 7', 'curso', 70],
  d: [278, 300, 'Ficha del paciente', 'Tomás', 'mié 7', 'curso', 45],
  e: [278, 490, 'Recordatorios', 'Vale', 'jue 8', 'curso', 30],
  f: [464, 190, 'Página para pedir hora', 'Vale', 'jue 8', 'cola', 0],
  g: [464, 410, 'Pruebas con la clínica', 'Ana', 'vie 9', 'cola', 0],
  h: [618, 300, 'Abrir la agenda', '', 'lun 12', 'meta', 0],
}
const ARCOS = ['ac', 'ad', 'bd', 'be', 'cf', 'df', 'dg', 'eg', 'fh', 'gh']
const CRITICA = ['bd', 'dg', 'gh']
const mapa = $('#mapa'), svg = $('svg', mapa), aviso = $('#aviso')
const nodo = {}, arco = {}
for (const [id, [x, y, titulo, quien, fecha, estado, avance]] of Object.entries(NODOS)) {
  const el = document.createElement('div')
  el.className = 'nodo' + (estado === 'meta' ? ' apertura' : '')
  el.dataset.e = estado
  el.setAttribute('aria-hidden', 'true')
  el.style.left = (x / 700) * 100 + '%'
  el.style.top = (y / 600) * 100 + '%'
  el.innerHTML = `<b>${titulo}</b><div>${quien ? `<i>${quien[0]}</i><span>${quien}</span>` : '<span>Apertura</span>'}<time>${fecha}</time></div>${estado === 'meta' ? '' : '<u></u>'}`
  el.style.setProperty('--p', '0%')
  mapa.append(el)
  nodo[id] = el
}
for (const par of ARCOS) {
  const [x1, y1] = NODOS[par[0]], [x2, y2] = NODOS[par[1]], m = (x1 + x2) / 2
  const d = `M${x1} ${y1}C${m} ${y1} ${m} ${y2} ${x2} ${y2}`
  arco[par] = ['arco', 'luz'].map((clase) => {
    const p = document.createElementNS('http://www.w3.org/2000/svg', 'path')
    p.setAttribute('d', d)
    p.setAttribute('pathLength', '1')
    p.setAttribute('class', clase)
    p.setAttribute('vector-effect', 'non-scaling-stroke')
    svg.append(p)
    return p
  })
}
const fecha = (id, texto, clase) => {
  const t = $('time', nodo[id])
  t.textContent = texto
  nodo[id].classList.toggle('mueve', clase === 'mueve')
}
const quien = (id, nombre) => {
  $('i', nodo[id]).textContent = nombre[0]
  $('span', nodo[id]).textContent = nombre
}
const dice = (texto, clase = '') => {
  aviso.textContent = texto
  aviso.className = 'aviso ' + clase
}
const critica = (si) => CRITICA.forEach((par) => arco[par].forEach((p) => p.classList.toggle('critico', si)))
function base(visible) {
  for (const [id, n] of Object.entries(NODOS)) {
    nodo[id].classList.toggle('ver', visible)
    nodo[id].classList.remove('atraso', 'mueve', 'cambia')
    nodo[id].style.setProperty('--p', (visible ? n[6] : 0) + '%')
    fecha(id, n[4])
    if (n[3]) quien(id, n[3])
  }
  for (const par of ARCOS) arco[par].forEach((p) => p.classList.toggle('ver', visible))
  critica(false)
  dice('Apertura: lunes 12')
}
async function vive(pausa) {
  base(false)
  await pausa(300)
  // El mapa se arma por columnas, de izquierda a derecha.
  for (const grupo of [['a', 'b'], ['c', 'd', 'e'], ['f', 'g'], ['h']]) {
    for (const id of grupo) {
      nodo[id].classList.add('ver')
      nodo[id].style.setProperty('--p', NODOS[id][6] + '%')
      for (const par of ARCOS) if (par[0] === id) arco[par][0].classList.add('ver')
    }
    await pausa(380)
  }
  for (const par of ARCOS) arco[par][1].classList.add('ver')
  await pausa(2300)
  // Una tarea se atrasa: Planit marca la ruta afectada y recalcula las fechas.
  nodo.d.classList.add('atraso')
  fecha('d', 'vie 9', 'mueve')
  dice('La ficha del paciente se atrasó 2 días', 'alerta')
  await pausa(700)
  critica(true)
  await pausa(450)
  fecha('g', 'mar 13', 'mueve')
  await pausa(450)
  fecha('h', 'mié 14', 'mueve')
  dice('Nueva apertura: miércoles 14', 'alerta')
  await pausa(2400)
  // Planit propone un cambio y el plan vuelve a su fecha.
  dice('Planit propone: Vale toma las pruebas', 'propone')
  await pausa(1100)
  quien('g', 'Vale')
  nodo.g.classList.add('cambia')
  await pausa(600)
  fecha('g', 'vie 9')
  await pausa(400)
  fecha('h', 'lun 12')
  critica(false)
  nodo.d.classList.remove('atraso')
  dice('Apertura: lunes 12, de nuevo a tiempo')
  await pausa(3800)
}
escena(mapa, vive, () => base(true))

// ---------- Tablero que se escribe solo ----------
// [columna, título, responsable, fecha, origen, columna final]
const TAREAS = [
  [2, 'Definir horarios de atención', 'Ana', 'lun 5', 'Acuerdo del lunes'],
  [2, 'Cargar la lista de pacientes', 'Tomás', 'mar 6', 'Acuerdo del lunes'],
  [1, 'Armar el calendario de citas', 'Ana', 'mié 7', 'Acuerdo del lunes'],
  [1, 'Crear la ficha del paciente', 'Tomás', 'vie 9', 'Acuerdo del martes'],
  [1, 'Enviar recordatorios por correo', 'Vale', 'jue 8', 'Hecho en Console', 2],
  [0, 'Publicar la página para pedir hora', 'Vale', 'jue 8', 'Acuerdo del martes', 1],
  [0, 'Probar la agenda con la clínica', 'Vale', 'vie 9', 'Propuesta de Planit'],
  [0, 'Abrir la agenda', 'Ana', 'lun 12', 'Acuerdo del lunes'],
]
const tablero = $('#tablero'), cols = all('.col', tablero)
const cuenta = () => cols.forEach((c) => ($('h3 span', c).textContent = all('.ficha', c).length))
function ficha(i, completa) {
  const [, titulo, quien, cuando, origen] = TAREAS[i]
  const el = document.createElement('article')
  el.className = 'ficha'
  el.innerHTML = `<b></b><div><span>PLA-${21 + i}</span><span>${quien}</span><span>${cuando}</span><span class="de${origen.includes('Console') ? ' console' : ''}">${origen}</span></div>`
  if (completa) $('b', el).textContent = titulo
  return el
}
function limpia() {
  all('.ficha', tablero).forEach((f) => f.remove())
  cuenta()
}
function lleno() {
  limpia()
  TAREAS.forEach((t, i) => cols[t[5] ?? t[0]].append(ficha(i, true)))
  cuenta()
}
async function escribe(pausa) {
  limpia()
  await pausa(350)
  const hechas = []
  for (let i = 0; i < TAREAS.length; i++) {
    const el = ficha(i, false)
    cols[TAREAS[i][0]].append(el)
    hechas.push(el)
    cuenta()
    for (const c of TAREAS[i][1]) {
      $('b', el).textContent += c
      await pausa(11)
    }
    await pausa(120)
  }
  await pausa(900)
  // Dos tareas avanzan solas de columna.
  for (let i = 0; i < TAREAS.length; i++) {
    if (TAREAS[i][5] == null) continue
    cols[TAREAS[i][5]].append(hechas[i])
    cuenta()
    await pausa(700)
  }
  await pausa(4200)
}
escena(tablero.closest('.workspace'), escribe, lleno)

// Cambio de vista con píldora deslizante, como los controles segmentados de Imba Context.
segmentado($('#vistas'), (i) => tablero.classList.toggle('lista', i === 1))
if (quieto()) lleno()

// ---------- Cronograma que se recalcula ----------
const DIAS = ['lun 5', 'mar 6', 'mié 7', 'jue 8', 'vie 9', 'lun 12', 'mar 13', 'mié 14']
// [título, responsable, día de inicio, días, estado]
const PLAN = [
  ['Horarios de atención', 'Ana', 0, 1, 'hecho'],
  ['Lista de pacientes', 'Tomás', 0, 2, 'hecho'],
  ['Calendario de citas', 'Ana', 1, 2, 'curso'],
  ['Ficha del paciente', 'Tomás', 2, 1, 'curso'],
  ['Recordatorios', 'Vale', 2, 2, 'curso'],
  ['Página para pedir hora', 'Vale', 3, 1, 'cola'],
  ['Pruebas con la clínica', 'Ana', 4, 1, 'cola'],
]
const crono = $('#crono'), carriles = $('.carriles', crono), hito = $('.hito', crono), cambios = $('.cambios ul', crono), propuesta = $('.propuesta', crono), aplicar = $('span', propuesta)
$('.dias', crono).innerHTML = DIAS.map((d, i) => `<span${i === 2 ? ' class="es-hoy"' : ''}>${d}</span>`).join('')
const fila = PLAN.map(([titulo, quien, , , estado]) => {
  const el = document.createElement('div')
  el.className = 'carril'
  el.innerHTML = `<div class="quien"><i>${quien[0]}</i><span>${titulo}</span></div><div class="pista"><u class="barra" data-e="${estado}"></u></div>`
  carriles.append(el)
  return { barra: $('.barra', el), cara: $('i', el) }
})
const pone = (i, inicio, dias, clase = '') => {
  const b = fila[i].barra
  b.style.setProperty('--s', inicio)
  b.style.setProperty('--l', dias)
  b.className = 'barra ' + clase
}
const apertura = (dia, tarde) => {
  hito.style.setProperty('--d', dia)
  hito.classList.toggle('tarde', tarde)
  $('span', hito).textContent = 'Apertura · ' + DIAS[dia]
}
const lista = (lineas, bien) => (cambios.innerHTML = lineas.map(([a, b]) => `<li${bien ? ' class="bien"' : ''}>${a}<b>${b}</b></li>`).join(''))
function aTiempo() {
  PLAN.forEach(([, , inicio, dias], i) => pone(i, inicio, dias))
  fila[6].cara.textContent = 'A'
  fila[6].cara.classList.remove('cambia')
  apertura(5, false)
  lista([['Todo va a tiempo', 'lun 12']], true)
  propuesta.classList.add('fuera')
  aplicar.className = ''
  aplicar.textContent = 'Aplicar'
}
function atrasado() {
  pone(3, 2, 3, 'atraso')
  pone(6, 5, 2, 'corre')
  apertura(7, true)
  lista([['Ficha del paciente', '+2 días'], ['Pruebas con la clínica', 'lun 12'], ['Apertura', 'mié 14']])
}
function ajustado() {
  pone(6, 4, 1)
  fila[6].cara.textContent = 'V'
  fila[6].cara.classList.add('cambia')
  apertura(5, false)
  lista([['Pruebas con la clínica', 'Vale · vie 9'], ['Apertura', 'lun 12']], true)
  aplicar.className = 'hecho'
  aplicar.textContent = 'Aplicado'
}
async function recalcula(pausa) {
  aTiempo()
  await pausa(1900)
  atrasado()
  await pausa(2300)
  propuesta.classList.remove('fuera')
  await pausa(2100)
  aplicar.classList.add('pulsa')
  await pausa(180)
  ajustado()
  await pausa(4200)
}
// En reposo se muestra el atraso con la propuesta a la vista.
escena(crono.closest('.workspace'), recalcula, () => (aTiempo(), atrasado(), propuesta.classList.remove('fuera')))
