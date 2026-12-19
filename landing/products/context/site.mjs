import {platformFor, macChip, orderDownloads} from './device.mjs'
import {mount} from './assets/recorder-wordmark.mjs'
const $=s=>document.querySelector(s), all=s=>[...document.querySelectorAll(s)]
const make=(tag,value='',cls='')=>{const el=document.createElement(tag);el.textContent=value;el.className=cls;return el}
const write=(s,value)=>$(s).textContent=value
const mq=matchMedia('(prefers-reduced-motion: reduce)')
const still=()=>mq.matches||new URLSearchParams(location.search).get('movimiento')==='reducido'
const logo=mount($('#wordmark'),{leads:true,leadDepth:190,start:1,timing:{draw:2350,hold:5200,undraw:1250,rest:80}})
$('.word').classList.add('ready')
for(const stroke of all('#wordmark .wm-stroke')){
 const guide=stroke.cloneNode()
 guide.removeAttribute('style')
 guide.removeAttribute('stroke-dashoffset')
 guide.setAttribute('class','outline')
 guide.setAttribute('opacity','.085')
 $('#wordmark').prepend(guide)
}
function motion(){
 document.documentElement.toggleAttribute('data-still',still())
 document.dispatchEvent(new Event('motionchange'))
}
mq.addEventListener('change',motion)
motion()

// Each scene owns its clock. No offscreen frames, delayed clicks or background timers.
function scene(root,run,rest=()=>{}){
 let inside=false,stop=null
 const sync=()=>{
  const play=inside&&!document.hidden&&!still()
  root.classList.toggle('playing',play)
  if(play&&!stop)stop=run()
  if(!play&&stop){stop();stop=null}
  if(still())rest()
 }
 new IntersectionObserver(([e])=>{
  inside=e.isIntersecting
  sync()
 },{rootMargin:'-65px 0px 0px'}).observe(root)
 document.addEventListener('motionchange',sync)
 document.addEventListener('visibilitychange',sync)
 sync()
}
function cycle(root,advance,ms){
 let next=0
 const delay=()=>{next=performance.now()+ms}
 const controls=root.matches('.handset')?$('.steps'):root
 controls.addEventListener('click',delay)
 scene(root,()=>{
  delay()
  const id=setInterval(()=>{
   if(performance.now()>=next&&!controls.querySelector(':focus-visible')){advance();delay()}
  },100)
  return ()=>clearInterval(id)
 })
}
function enter(el,i=0){
 if(!still()&&el.getBoundingClientRect().bottom>0&&el.getBoundingClientRect().top<innerHeight)el.animate([{opacity:0,translate:'0 12px'},{opacity:1,translate:'0 0'}],{duration:450,delay:i*65,fill:'backwards',easing:'cubic-bezier(.2,.8,.2,1)'})
}
const cta=$('.cta')
function reset(){cta.style.removeProperty('--mx');cta.style.removeProperty('--my')}
for(const type of ['pointerleave','pointerdown','pointercancel','focus','blur'])cta.addEventListener(type,reset)
document.addEventListener('motionchange',reset)
$('.intro').onpointermove=e=>{
 if(still()||e.pointerType!=='mouse'||!matchMedia('(any-pointer:fine)').matches)return
 $('.intro').style.setProperty('--light',65+e.clientX/innerWidth*14+'%')
 if(cta.contains(e.target)&&!e.buttons){
 const r=cta.getBoundingClientRect()
 cta.style.setProperty('--mx',(e.clientX-r.x-r.width/2)*.06+'px')
 cta.style.setProperty('--my',(e.clientY-r.y-r.height/2)*.12+'px')
 }
}
function group(selector,root,render,ms=4200,pill=false){
 const box=$(selector),buttons=all(selector+' button')
 const slider=make('span','','pill')
 if(pill)box.append(slider)
 let current=0
 function position(){
 const b=buttons[current]
 slider.style.width=b.offsetWidth+'px'
 slider.style.transform='translateX('+b.offsetLeft+'px)'
 }
 function choose(i,arg){
 current=i
 buttons.forEach((b,j)=>b.setAttribute('aria-pressed',i===j))
 if(pill)position()
 render(i,arg)
 }
 buttons.forEach((b,i)=>b.onclick=()=>choose(i))
 if(pill){const ro=new ResizeObserver(position);buttons.forEach(b=>ro.observe(b))}
 choose(0)
 cycle($(root),()=>choose((current+1)%buttons.length),ms)
 return choose
}
for(const wave of all('.wave')){
 for(let i=0;i<(wave.closest('.sound')?60:wave.closest('.origin')?64:26);i++){
 const bar=make('i')
 bar.style.height=(18+Math.abs(Math.sin(i*8)*Math.cos(i*.22))*81)+'%'
 bar.style.setProperty('--lag',-i*.113+'s')
 wave.append(bar)
 }
}
const clips=[
 ['Ana','00:03','Yo preparo la presentación para el jueves.','Tarea','Preparar la presentación','Ana','Jueves'],
 ['Diego','00:16','Mostremos los asientos antes de confirmar.','Decisión','Mostrar los asientos disponibles','Equipo','Hoy'],
 ['Ana','00:28','¿Quién va a aprobar el prototipo?','Pendiente','Definir quién aprueba el prototipo','Sin asignar','Por definir']
]
function record(i){
 const [who,time,line,type,action,owner,date]=clips[i]
 for(const [s,value] of Object.entries({'#speaker':who,'.clock':time,'#phrase':'«'+line+'»','#kind':i?type:'Tarea de Ana','#task':action,'#due':date}))write(s,value)
 all('.sound i').forEach((b,j)=>b.classList.toggle('heard',j<12+i*21))
 enter($('.quote'));enter($('.outcome'),1)
}
record(0)
scene($('#board'),()=>{
 let i=0
 logo.set(0);logo.play('loop')
 record(0)
 const timer=setInterval(()=>record(++i%clips.length),4500)
 return ()=>{clearInterval(timer);logo.set(1)}
},()=>logo.set(1))
const circuit=$('.circuit')
const leads=[...circuit.querySelectorAll('path')]
for(const path of leads){
 path.setAttribute('pathLength','100')
 const pulse=path.cloneNode()
 pulse.classList.add('pulse')
 path.after(pulse)
}
group('.clients','.exchange',i=>{
 all('.extract').forEach((el,j)=>el.classList.toggle('lit',i===3||i===j))
 leads.forEach((p,j)=>p.classList.toggle('lit',!j||i===j-1))
},3500)
const tones=['#96c5ff','#ffb2ce','#8ae0c7','#c2b0ff','#ffcc94']
const tint=(el,i)=>el.style.setProperty('--tone',tones[i])
const accounts=all('.accounts button')
const events=[[0,'Revisión de producto'],[2,'Sesión de diseño'],[1,'Almuerzo familiar'],[2,'Prueba del prototipo'],[0,'Planificación semanal']]
function agenda(){
 $('.schedule').replaceChildren()
 events.forEach(([a,title],i)=>{
 const slot=make('div',['09','10','13','15','17'][i]+':00','slot')
 if(accounts[a].ariaPressed==='true'){
 const card=make('div',title,'event')
 card.append(make('small',accounts[a].textContent))
 tint(card,a);card.style.setProperty('--indent',a*8+'%')
 slot.append(card);enter(card,i)
 }
 $('.schedule').append(slot)
 })
}
accounts.forEach((b,i)=>tint(b,i))
const projects=[
 ['Tu proyecto',12,3,'Hoy',21,47,'Revisión de producto','Preparar la presentación'],
 ['Diseño',9,2,'Hoy',65,18,'Sesión de diseño','Revisar las pantallas'],
 ['Ventas',7,1,'Ayer',79,55,'Previsión trimestral','Enviar la propuesta'],
 ['Producto',5,4,'Martes',49,81,'Prueba del prototipo','Confirmar participantes'],
 ['Equipo',4,2,'Lunes',29,17,'Planificación semanal','Asignar responsables']
]
const file=$('#file'),search=$('#catalog input')
let selected=0
function detail(i){
 selected=i;file.hidden=false
 const [title,n,t,last,,,meeting,task]=projects[i]
 write('#file h3',title)
 $('#history').replaceChildren(make('small','Última reunión · '+last),make('p',meeting),make('small','Próxima tarea'),make('p',task),make('small',n+' reuniones · '+t+' tareas'))
 all('.node').forEach((b,j)=>b.setAttribute('aria-pressed',i===j))
 enter(file)
}
projects.forEach(([title,n,,,x,y],i)=>{
 const b=make('button','','node')
 b.style.left=x+'%';b.style.top=y+'%';tint(b,i)
 b.append(make('b',n),make('span',title))

 $('.orbits').append(b)
})
const normalize=s=>s.normalize('NFD').replace(/\p{M}/gu,'').toLowerCase().trim()
function list(){
 const rows=$('.rows'),head=make('div','','tablehead')
 for(const label of ['Proyecto','Reuniones','Tareas','Actividad'])head.append(make('span',label))
 rows.replaceChildren(head)
 projects.forEach(([title,n,t,last],i)=>{
 if(!normalize(search.value).split(/\s+/).every(term=>normalize(title).includes(term)))return
 const b=make('button')
 b.append(make('b',title),make('span',n),make('span',t),make('span',last))
 tint(b,i)

 rows.append(b);enter(b,i)
 })
 if(rows.children.length===1)rows.append(make('p','Sin coincidencias. Prueba con otra palabra.','empty'))
}
$('#name').oninput=e=>{
 const value=e.target.value.trim()||'Tu proyecto'
 projects[0][0]=value
 all('[data-project]:not(#file h3),.node:first-of-type span').forEach(el=>el.textContent=value)
 if(selected===0)write('#file h3',value)
 list()
}
const stage=$('.workspace'),pointer=$('.pointer'),tabs=all('.switch span')
const panels=all('.views .panel')
function show(i){
 tabs.forEach((tab,j)=>tab.classList.toggle('current',i===j))
 write('#currentView',tabs[i].textContent)
 panels.forEach((panel,j)=>{panel.hidden=i!==j;if(i===j)enter(panel)})
 file.hidden=true
 if(i===0){
  accounts.forEach(b=>b.ariaPressed='true')
  agenda()
 }else if(i===1){
  all('.node').forEach((b,j)=>{b.ariaPressed='false';enter(b,j)})
 }else{
  search.value=''
  list()
 }
}
function point(target){
 const p=stage.getBoundingClientRect(),r=target.getBoundingClientRect()
 const scale=stage.offsetWidth/p.width
 pointer.style.transform='translate3d('+(r.left-p.left+r.width*.54)*scale+'px,'+(r.top-p.top+r.height*.54)*scale+'px,0)'
}
function tap(){
 pointer.classList.remove('tap')
 void pointer.offsetWidth
 pointer.classList.add('tap')
}
show(0)
scene(stage,()=>{
 const events=[
  [0,()=>{show(0);point(tabs[0])}],
  [650,()=>point(accounts[1])],
  [1420,()=>{tap();accounts[1].ariaPressed='false';agenda()}],
  [2180,()=>{tap();accounts[1].ariaPressed='true';agenda()}],
  [3060,()=>point(tabs[1])],
  [3870,()=>{tap();show(1)}],
  [4490,()=>point($('.node'))],
  [5280,()=>{tap();detail(0);point($('.node'))}],
  [6570,()=>point($('#file h3'))],
  [7100,()=>point(tabs[2])],
  [7900,()=>{tap();show(2)}],
  [8480,()=>point(search)],
  [9250,()=>{tap();search.value='Di';list()}],
  [9440,()=>{search.value='Diseño';list()}],
  [10100,()=>point($('.rows button'))],
  [11020,()=>point(tabs[0])],
  [11800,tap]
 ]
 let frame=0,begin=performance.now(),idx=0
 function tick(now){
  if(now-begin>=11850){begin=now;idx=0}
  while(idx<events.length&&now-begin>=events[idx][0])events[idx++][1]()
  frame=requestAnimationFrame(tick)
 }
 frame=requestAnimationFrame(tick)
 return ()=>cancelAnimationFrame(frame)
},()=>show(0))
group('.steps','.handset',i=>{
 const device=$('.handset')
 device.dataset.step=i
 device.classList.toggle('detail',i===2)
 all('.mobileScene').forEach((el,j)=>{el.hidden=j!==i;if(i===j)enter(el)})
},4700,true)
scene($('.capture'),()=>{
 let n=20;write('.duration','00:20')
 const timer=setInterval(()=>{n=n>=24?20:n+1;write('.duration','00:'+n)},1000)
 return ()=>clearInterval(timer)
})
{
const menu = $('#downloads')
const panel = $('.menu')
const list = $('.platforms')
const os = platformFor(navigator)
const choices = [...list.querySelectorAll('a')]
const match = choices.find(a => a.dataset.os === os)
const heading = $('.finale h2')
const label = {mac:'Mac', windows:'Windows', android:'Android', ios:'iOS'}
let opener = menu.querySelector('summary')

function populate(chip = '') {
  const ordered = orderDownloads(choices, os, chip)
  const preferred = match && ordered[0]
  const known = os !== 'mac' || chip
  const status = preferred ? (chip ? preferred.querySelector('strong').textContent : label[os]) : ''
  panel.replaceChildren()
  if (status) {
    panel.append(make('p', known ? 'Tu dispositivo' : 'Tu Mac', 'detected'))
    heading.textContent = 'Imba para ' + status
  }
  for (const link of ordered) {
    link.classList.toggle('recommended', link === preferred && Boolean(known))
    list.append(link)
    panel.append(link.cloneNode(true))
  }
}
populate()
if (os === 'mac') macChip(navigator).then(chip => {
  // Don't move a download target once someone has started choosing.
  if (chip && !menu.open && !list.matches(':hover,:focus-within')) populate(chip)
})

cta.setAttribute('aria-controls', panel.id)
cta.setAttribute('aria-expanded', 'false')
cta.setAttribute('role', 'button')
cta.addEventListener('keydown', event => {
  if (event.key === ' ') { event.preventDefault(); cta.click() }
})
cta.addEventListener('click', event => {
  if (event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return
  event.preventDefault()
  opener = cta
  menu.open = !menu.open
  if (menu.open) {
    panel.scrollTop = 0
    panel.querySelector('a').focus({preventScroll:true})
  }
})
menu.querySelector('summary').addEventListener('click', event => { opener = event.currentTarget })
menu.addEventListener('toggle', () => {
  cta.setAttribute('aria-expanded', String(menu.open))
  if (menu.open) panel.scrollTop = 0
})
document.addEventListener('click', event => {
  if (cta.contains(event.target)) return
  if (!menu.contains(event.target) || event.target.closest('a')) menu.open = false
})
document.addEventListener('focusin', event => {
  if (!menu.contains(event.target) && !cta.contains(event.target)) menu.open = false
})
document.addEventListener('keydown', event => {
  if (event.key === 'Escape' && menu.open) { menu.open = false; opener.focus() }
})
}
function mountFilm(video) {
  let visible = false, manual = false, autoPause = false, tries = 0, timer = 0, run = 0
  const active = () => visible && !document.hidden && !still()
  const sync = () => {
    clearTimeout(timer)
    if (!active()) { tries = 0; run++; if (!video.paused) { autoPause = true; video.pause() } return }
    if (manual || video.ended || !video.paused || tries >= 3) return
    const id = ++run
    video.playsInline = true
    video.play().then(() => { if (id === run) tries = 0 }, err => {
      if (id === run && err.name === 'AbortError' && active() && !manual && ++tries < 3) timer = setTimeout(sync, 300 * tries)
    })
  }
  video.addEventListener('pause', () => { if (!autoPause && !video.ended && active()) manual = true; autoPause = false })
  video.addEventListener('play', () => { manual = autoPause = false; tries = 0; clearTimeout(timer) })
  let observer
  const header=$('header')
  new ResizeObserver(()=>{
    observer?.disconnect()
    observer=new IntersectionObserver(entries=>{
      visible=entries[entries.length-1].isIntersecting
      sync()
    },{rootMargin:'-'+header.offsetHeight+'px 0px 0px'})
    observer.observe(video)
  }).observe(header)
  for (const ev of ['visibilitychange', 'motionchange']) document.addEventListener(ev, sync)
}
const rowsObserver=new IntersectionObserver(entries=>{
 for(const e of entries)e.target.classList.toggle('visible',e.isIntersecting)
})
all('.compare tbody tr').forEach(row=>rowsObserver.observe(row))

function bindVolume(video, button) {
  if (!video || !button) return;
  const sync = () => {
    const muted = video.muted || video.volume === 0;
    const label = muted ? 'Activar sonido' : 'Silenciar';
    button.dataset.muted = String(muted);
    button.setAttribute('aria-label', label);
    button.title = label;
  };
  button.addEventListener('click', (e) => {
    e.stopPropagation();
    const muted = video.muted || video.volume === 0;
    if (muted && video.volume === 0) video.volume = 0.65;
    video.muted = !muted;
    sync();
  });
  video.addEventListener('volumechange', sync);
  sync();
}

bindVolume($('video'),$('.volume'))
mountFilm($('video'))
for(const box of all('.handset,.headline,.heading,.split>div:first-child')){
 new IntersectionObserver(([e])=>box.classList.toggle('seen',e.isIntersecting)).observe(box)
}


// Draw the renderer's JavaScript down the full height of the section.
function matrixRain(section) {
  const canvas = document.createElement('canvas')
  const ctx = canvas.getContext('2d')
  if (!ctx) return () => {}
  canvas.setAttribute('aria-hidden', 'true')
  section.prepend(canvas)
  const source = matrixRain.toString().replace(/\s+/g, '')
  const pitch = 15
  let columns, width, height, frame
  function resize() {
    width = section.clientWidth
    height = section.clientHeight
    const scale = Math.min(devicePixelRatio, 2)
    canvas.width = Math.round(width * scale)
    canvas.height = Math.round(height * scale)
    ctx.scale(scale, scale)
    ctx.font = '13px Mono, monospace'
    ctx.textAlign = 'center'
    ctx.textBaseline = 'middle'
    columns = Array.from({length: Math.ceil(width / 17)}, (_, i) => ({
      x: i * 17 + 8,
      length: 9 + Math.floor(Math.random() * 17),
      speed: 85 + Math.random() * 145,
      offset: Math.random() * (height + 220),
      seed: Math.floor(Math.random() * source.length)
    }))
  }
  resize()
  const size = new ResizeObserver(resize)
  size.observe(section)

  const start = performance.now()
  let last = -Infinity
  function draw(now) {
    frame = requestAnimationFrame(draw)
    if (now - last < 40) return
    last = now
    const seconds = (now - start) / 1000
    const intensity = 0.32 + 0.68 * Math.max(0, 1 - seconds / 2)
    ctx.clearRect(0, 0, width, height)
    for (const {x, length, speed, offset, seed} of columns) {
      const distance = offset + seconds * speed
      const head = distance % (height + length * pitch)
      const first = seed + Math.floor(distance / pitch)
      for (let i = 0; i < length; i++) {
        const y = head - i * pitch
        if (y < -pitch) break
        if (y > height + pitch) continue
        ctx.globalAlpha = intensity * (1 - i / length) ** 1.5
        ctx.fillStyle = i === 0 ? '#e1f4ff' : i < 4 ? '#96caff' : '#5199f6'
        ctx.fillText(source[(first - i + source.length) % source.length], x, y)
      }
    }
  }
  draw(start)
  return () => {
    cancelAnimationFrame(frame)
    size.disconnect()
    canvas.remove()
  }
}

const integrations = $('#integraciones')
if ('IntersectionObserver' in window && 'ResizeObserver' in window) {
  let revealed = false
  scene(integrations, () => {
    const stop = matrixRain(integrations)
    const animations = []
    if (!revealed && integrations.animate) {
      revealed = true
      const bounds = integrations.getBoundingClientRect()
      const parts = integrations.querySelectorAll('p,h2,h3,li')
      for (const part of parts) {
        const {top, left} = part.getBoundingClientRect()
        const delay = 150 + 850 * (top - bounds.top) / bounds.height + 150 * (left - bounds.left) / bounds.width
        animations.push(part.animate([
          {clipPath: 'inset(0 0 100%)', opacity: 0, filter: 'brightness(2.5)'},
          {clipPath: 'inset(0)', opacity: 1, filter: 'brightness(1)'}
        ], {duration: 490, delay, fill: 'backwards', easing: 'ease-out'}))
      }
    }
    return () => {
      animations.forEach(animation => animation.cancel())
      stop()
    }
  })
}
