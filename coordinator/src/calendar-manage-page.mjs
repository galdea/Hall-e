export function managementPage() {
  const nonce=crypto.randomUUID().replaceAll('-','');
  return new Response(`<!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Imba Context</title><style nonce="${nonce}">
*{box-sizing:border-box}body{background:#f7f8f4;color:#163831;margin:0;font:16px/1.5 system-ui,sans-serif}
main{max-width:570px;margin:auto;padding:clamp(22px,7vw,70px) 20px}header{font-weight:750;color:#08685a}
h1{font-size:clamp(27px,6vw,36px);letter-spacing:-.045em;line-height:1.16;margin:32px 0 10px}
p{margin:0 0 18px;color:#45605b}section{margin:18px 0;padding:16px;background:white;border-radius:20px;border:1px solid #dae5df}
button,label{font:inherit;cursor:pointer;min-height:46px;border:0;display:flex;align-items:center;gap:10px;overflow-wrap:anywhere}
button{background:#e2f2eb;color:#005b50;font-weight:600;border-radius:14px;justify-content:center;padding:10px 14px;width:100%;margin:8px 0}
button.primary{background:#00695c;color:white}button:disabled{opacity:.55;cursor:default}
input{accent-color:#00695c;min-width:20px;height:20px}small{display:block;color:#546762}
.row{display:flex;align-items:center;justify-content:space-between;gap:4px;padding:8px 0}
.row button{width:auto;background:white;font-size:14px;padding:6px}.row label{min-width:0}
#message{color:#964127}strong{display:block;margin-bottom:10px}
</style></head><body><main><header>Imba Context</header><h1></h1><p></p><div id="panel"></div><div role="status" id="message"></div></main>
<script nonce="${nonce}">(${mount})()</script></body></html>`,{headers:{
    'Content-Type':'text/html; charset=utf-8','Cache-Control':'no-store','Referrer-Policy':'no-referrer',
    'X-Content-Type-Options':'nosniff','X-Robots-Tag':'noindex',
    'Content-Security-Policy':"default-src 'none'; base-uri 'none'; frame-ancestors 'none'; form-action 'none'; connect-src 'self'; script-src 'nonce-"+nonce+"'; style-src 'nonce-"+nonce+"'"
  }});
}

// Ship literal browser code so Worker bundling cannot inject helpers into the page.
const mount=String.raw`function mount(){
  let key=location.hash.slice(1), working=false, selected=new Set(), known=new Set(), timer;
  history.replaceState(null,'',location.pathname);
  const es=navigator.language.startsWith('es'), t=(a,b)=>es?a:b;
  document.documentElement.lang=es?'es':'en';
  const panel=document.querySelector('#panel'), message=document.querySelector('#message');
  document.querySelector('h1').textContent=t('Protege tus horarios','Protect your time');
  document.querySelector('p').textContent=t('Elige de 2 a 5 calendarios para los próximos 21 días. Si tienes una reunión en uno, Imba marca ese horario como ocupado en los demás. Al cancelarla, retira el bloqueo cuando recibe el cambio.','Choose 2 to 5 calendars for the next 21 days. When you have a meeting in one, Imba marks that time busy in the others. When you cancel, Imba removes the block once it receives the change.');
  function add(parent,tag,text='',cls=''){
    const el=document.createElement(tag);el.textContent=text;el.className=cls;parent.append(el);return el;
  }
  function button(parent,title,action,cls){
    const b=add(parent,'button',title,cls);b.onclick=()=>run(action);return b;
  }
  async function call(action,body={}){
    const res=await fetch(location.pathname+'/'+action,{method:'POST',credentials:'omit',redirect:'error',
      headers:{Authorization:'Bearer '+key,'Content-Type':'application/json'},body:JSON.stringify(body)});
    if(res.status===401) {key='';throw Error();}
    if(!res.ok)throw Error();
    return res.status===204?null:res.json();
  }
  async function run(fn){
    if(working)return;
    working=true;panel.inert=true;message.textContent='';
    try{await fn();}catch{
      if(!key)panel.replaceChildren();
      message.textContent=key?t('No pudimos actualizar los calendarios. Vuelve a intentarlo.','Could not update calendars. Try again.'):
        t('Abre los ajustes de calendario desde Imba Context para continuar.','Reopen calendar settings in Imba Context to continue.');
      if(key&&!panel.children.length)button(panel,t('Reintentar','Retry'),refresh);
    }finally{working=false;panel.inert=false;}
  }
  async function connect(provider){
    const popup=window.open('about:blank','_blank');
    if(!popup){message.textContent=t('Permite abrir otra pestaña para conectar tu cuenta.','Allow a new tab to connect your account.');return;}
    popup.opener=null;
    try{
      const url=new URL((await call('connect',{provider})).url);
      if(url.origin!==(provider==='google'?'https://accounts.google.com':'https://login.microsoftonline.com'))throw Error();
      popup.location.replace(url.href);
    }catch(e){popup.close();throw e;}
  }
  async function refresh(){
    clearTimeout(timer);
    const data=await call('state'), active=data.mode!=='off', removing=data.mode==='remove';
    const ids=new Set(data.accounts.map(a=>a.id));
    selected=active?new Set(data.targets):new Set([...selected].filter(id=>ids.has(id)));
    if(!active)for(const id of ids)if(!known.has(id)&&selected.size<5)selected.add(id);
    known=ids;
    panel.replaceChildren();
    const box=add(panel,'section');
    add(box,'strong',data.failed?t('Revisa la conexión','Check connection'):removing?t('Retirando bloqueos','Removing blocks'):data.pending?t('Sincronizando…','Syncing…'):active?t('Protección activa','Protection on'):t('Calendarios principales','Primary calendars'));
    if(data.trial)add(box,'p',t('Solo eventos de prueba','Test events only'));
    if(data.attention)add(box,'p',t('Cruces por revisar · ','Conflicts to review · ')+data.attention);
    if(data.lastSync)add(box,'small',t('Última sincronización · ','Last synced · ')+new Date(data.lastSync).toLocaleString());
    const change=async(action,body)=>{await call(action,body);await refresh();};
    for(const a of data.accounts){
      const row=add(box,'div','','row'), label=add(row,'label'), input=add(label,'input');
      input.type='checkbox';input.checked=selected.has(a.id);input.disabled=active;
      input.onchange=()=>{if(input.checked)selected.add(a.id);else selected.delete(a.id);update();};
      add(add(label,'span',a.email),'small',a.provider==='google'?'Google':'Outlook');
      if(!active)button(row,t('Quitar','Remove'),()=>change('disconnect',{id:a.id}));
    }
    if(!active)for(const provider of data.availableProviders)
      button(box,t('Conectar ','Connect ')+(provider==='google'?'Google':'Outlook'),()=>connect(provider));
    if(!active&&!data.availableProviders.length)add(box,'p',t('Conexiones aún no disponibles','Connections unavailable'));
    add(box,'small',t('Los bloques son privados. No incluyen títulos, invitados ni enlaces.','Blocks are private. Titles, guests and links stay out.'));
    const label=add(panel,'label'), decline=add(label,'input');
    decline.type='checkbox';decline.checked=data.mode==='decline';
    add(label,'span',t('Rechazar invitaciones nuevas que se crucen y avisar al organizador','Decline new conflicting invitations and notify the organizer'));
    const note=add(panel,'small',t('Solo te avisaremos de los cruces.','We’ll only alert you about conflicts.'));
    const save=button(panel,active?t('Guardar y sincronizar','Save and sync'):t('Activar protección','Turn on protection'),
      ()=>change('save',{mode:decline.checked?'decline':'notify',targets:[...selected]}),'primary');
    function update(){
      const restricted=data.trial||(!data.outlookResponses&&data.accounts.some(a=>selected.has(a.id)&&a.provider==='outlook'));
      if(restricted)decline.checked=false;
      label.style.display=restricted||removing?'none':'flex';
      note.hidden=decline.checked||removing;
      note.style.display=note.hidden?'none':'block';
      save.disabled=removing||data.pending||selected.size<2||selected.size>5;
    }
    decline.onchange=update;update();
    if(active&&(!removing||data.failed))button(panel,t('Desactivar y retirar bloqueos','Turn off and remove blocks'),()=>change('save',{mode:'remove'}));
    button(panel,t('Actualizar','Refresh'),refresh);
    if(data.pending)timer=setTimeout(()=>run(refresh),4000);
  }
  document.addEventListener('visibilitychange',()=>{if(!document.hidden&&key)run(refresh);});
  run(async()=>{if(!/^[a-f0-9]{64}$/.test(key)){key='';throw Error();}key=(await call('exchange')).token;await refresh();});
}`;
