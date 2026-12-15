// Isolated two-calendar trial. Install as an unshared standalone Apps Script.
// The only payload is a versioned set of UTC intervals. No event IDs are exported.
const OPTIONS = /*CONFIG*/null;
const DAY = 86400000;
function install(){
  if(!OPTIONS || !OPTIONS.enabled)throw Error('disabled');
  stop();
  syncBusy();
  ScriptApp.newTrigger('syncBusy').timeBased().everyMinutes(1).create();
}
function stop(){
  for(const t of ScriptApp.getProjectTriggers())if(t.getHandlerFunction()==='syncBusy')ScriptApp.deleteTrigger(t);
}
function utc(t){return new Date(t).toISOString().slice(0,19)+'Z'}
function slot(start,end){
  const a=Date.parse(start),b=Date.parse(end);
  if(!Number.isFinite(a)||!Number.isFinite(b)||b<=a)throw Error('invalid slot');
  return utc(Math.floor(a/1000)*1000)+'/'+utc(Math.ceil(b/1000)*1000);
}
function parseState(raw,now){
  const x=JSON.parse(raw);
  if(!Array.isArray(x)||x.length>200)throw Error('invalid state');
  const result=new Set();
  for(const key of x){
    if(typeof key!=='string'||key.length!==41||key!==slot(...key.split('/')))throw Error('invalid time');
    const [a,b]=key.split('/').map(Date.parse);
    if(a>now+22*DAY||a<now-3*DAY||b>now+24*DAY||b-a>2*DAY)throw Error('outside range');
    if(b>now)result.add(key);
  }
  return result;
}
function inspect(events,marker,now){
  const busy=new Set(),blocks=[];
  for(const e of events){
    if(!e||!e.id)throw Error('incomplete event');
    if(e.status==='cancelled')continue;
    const own=e.extendedProperties?.private?.imbaMail;
    if(own&&own!==marker)throw Error('other relay');
    if(own){
      const k=slot(e.start.dateTime,e.end.dateTime);
      if(!e.id.startsWith('1bba')||!e.organizer?.self||e.summary!=='Ocupado'||e.visibility!=='private'||
         e.transparency==='transparent'||e.attendees?.length||e.description||e.location||e.conferenceData||
         e.attachments?.length||e.recurringEventId||e.recurrence||!e.etag||e.extendedProperties.private.slot!==k)
        throw Error('edited block');
      blocks.push({id:e.id,key:k,etag:e.etag});continue;
    }
    if(e.start?.date||e.transparency==='transparent'||e.eventType==='workingLocation'||
       e.attendees?.some(a=>a.self&&['declined','needsAction'].includes(a.responseStatus)))continue;
    const k=slot(e.start?.dateTime,e.end?.dateTime);
    if(Date.parse(e.end.dateTime)>now&&Date.parse(e.end.dateTime)-Date.parse(e.start.dateTime)<=2*DAY)busy.add(k);
  }
  if(busy.size>200)throw Error('too many slots');
  return {busy:[...busy].sort(),blocks};
}
function plan(local,remote){
  const add=new Set(remote),remove=[];
  for(const k of local.busy)add.delete(k);
  for(const b of local.blocks)if(!add.delete(b.key))remove.push(b);
  return {remove,add:[...add]};
}
function readCalendar(id,now,c){
  let events=[],token;
  do{
    const page=Calendar.Events.list(id,{timeMin:utc(now),timeMax:utc(now+21*DAY),singleEvents:true,showDeleted:false,maxResults:250,pageToken:token,
      fields:'items(id,status,start,end,eventType,transparency,attendees(self,responseStatus),extendedProperties/private,organizer/self,summary,description,location,visibility,etag,recurringEventId,recurrence,conferenceData/conferenceId,attachments/fileId),nextPageToken'});
    if(!Array.isArray(page.items)||(page.kind&&page.kind!=='calendar#events'))throw Error('incomplete page');
    events=events.concat(page.items||[]);token=page.nextPageToken;
    if(events.length>1200)throw Error('too many events');
  }while(token);
  return inspect(events,c.marker,now);
}
function header(headers,name){return headers.find(h=>h.name.toLowerCase()===name)?.value||''}
function verified(headers,peer,domain=peer.split('@')[1]){
  const from=header(headers,'from').trim().toLowerCase();
  if(from!==peer&&!from.endsWith('<'+peer+'>'))return false;
  const auth=header(headers,'authentication-results').replace(/\s+/g,' ').toLowerCase();
  return auth.startsWith('mx.google.com;')&&/\bdmarc=pass\b/.test(auth)&&
    auth.split('header.from=')[1]?.split(/[ ;]/)[0]===domain && /\bdkim=pass\b/.test(auth);
}
function receive(c,p,now){
  const prefix=c.tag+'O ';
  const items=Gmail.Users.Messages.list('me',{q:'in:anywhere from:'+c.peer+' subject:'+c.tag+'O newer_than:2d',maxResults:12}).messages||[];
  let high=Number(p.getProperty('version')||0),selected=null;
  for(const m of items){
    if(m.id===p.getProperty('lastId'))continue;
    const mail=Gmail.Users.Messages.get('me',m.id,{format:'full'}),headers=mail.payload.headers;
    const sub=header(headers,'subject');
    if(!sub.startsWith(prefix)||!verified(headers,c.peer,c.signingDomain))continue;
    const version=Date.parse(sub.slice(prefix.length));
    if(!Number.isFinite(version)||utc(version)!==sub.slice(prefix.length)||version<=high||version>now+120000||version<now-DAY)continue;
    const parts=[mail.payload];let payload;
    while(parts.length){
      const part=parts.shift();parts.push(...(part.parts||[]));
      if(!part.body?.data||!['text/plain','text/html'].includes(part.mimeType))continue;
      const text=Utilities.newBlob(typeof part.body.data==='string'?Utilities.base64DecodeWebSafe(part.body.data.replace(/\+/g,'-').replace(/\//g,'_')):part.body.data).getDataAsString();
      const match=text.match(/IMBA1:([a-zA-Z0-9+/=]+):END/);
      if(match){payload=Utilities.newBlob(Utilities.base64Decode(match[1])).getDataAsString();break}
    }
    if(!payload)throw Error('invalid payload');
    parseState(payload,now);
    high=version;selected={version:String(version),lastId:m.id,received:payload};
  }
  if(selected)p.setProperties(selected);
  if(!high||high<now-DAY)return null;
  return parseState(p.getProperty('received'),now);
}
function syncBusy(){
  const c=OPTIONS;
  if(!c||!c.enabled)return;
  const lock=LockService.getScriptLock();if(!lock.tryLock(500))return;
  try{
    const now=Date.now(),props=PropertiesService.getScriptProperties();
    if(!Number.isFinite(Date.parse(c.until))||now>=Date.parse(c.until)){stop();return}
    if(c.primary!==false || Gmail.Users.getProfile('me').emailAddress.toLowerCase()!==c.google)throw Error('wrong account');
    const id=c.calendar;
    const cal=Calendar.CalendarList.get(id);
    if(cal.summary!==c.label||cal.id!==id||!!cal.primary!==c.primary||cal.accessRole!=='owner')throw Error('scope');
    const local=readCalendar(id,now,c);
    if(local.busy.some(k=>!c.slots.includes(k)))throw Error('unexpected slot');
    const raw=JSON.stringify(local.busy);
    if(raw!==props.getProperty('sent')||Number(props.getProperty('sentAt')||0)<now-6*3600000){
      if(now-Number(props.getProperty('sentAt')||0)<45000)return;
      MailApp.sendEmail(c.peer,c.tag+'G '+utc(now),'IMBA1:'+Utilities.base64Encode(raw)+':END');
      props.setProperties({sent:raw,sentAt:String(now)});
    }
    const remote=receive(c,props,now);if(remote===null)return;
    if([...remote].some(k=>!c.slots.includes(k)))throw Error('unexpected remote slot');
    const changes=plan(local,remote);
    for(const b of changes.remove.slice(0,20)){
      const endpoint='https://www.googleapis.com/calendar/v3/calendars/'+encodeURIComponent(id)+'/events/'+encodeURIComponent(b.id)+'?sendUpdates=none';
      const resp=UrlFetchApp.fetch(endpoint,{method:'delete',headers:{Authorization:'Bearer '+ScriptApp.getOAuthToken(),'If-Match':b.etag},followRedirects:false,muteHttpExceptions:true});
      if(![204,404,410].includes(resp.getResponseCode()))throw Error('conditional delete failed');
    }
    for(const key of changes.add.slice(0,20)){
      const [a,b]=key.split('/');
      Calendar.Events.insert({id:'1bba'+Utilities.getUuid().replace(/-/g,''),summary:'Ocupado',visibility:'private',transparency:'opaque',
        start:{dateTime:a},end:{dateTime:b},reminders:{useDefault:false},extendedProperties:{private:{imbaMail:c.marker,slot:key}}},id,{sendUpdates:'none'});
    }
  }finally{lock.releaseLock()}
}
