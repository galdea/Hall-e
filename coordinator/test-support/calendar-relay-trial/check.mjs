import test from 'node:test';
import assert from 'node:assert/strict';
import vm from 'node:vm';
import {readFileSync} from 'node:fs';
const relay=vm.createContext({});
vm.runInContext(readFileSync(new URL('Relay.gs',import.meta.url),'utf8'),relay);
const now=Date.parse('2026-12-14T11:00Z'), k='2026-12-14T13:00:00Z/2026-12-14T13:30:00Z';
const other=k.replaceAll('T13:','T14:'),marker='test';
const evt=(key=k)=>({id:'1bba1',start:{dateTime:key.split('/')[0]},end:{dateTime:key.split('/')[1]},etag:'v1',organizer:{self:true}});
const block=(key=k)=>({...evt(key),summary:'Ocupado',visibility:'private',extendedProperties:{private:{imbaMail:marker,slot:key}}});
const plan=(events,keys)=>JSON.parse(JSON.stringify(relay.plan(relay.inspect(events,marker,now),relay.parseState(JSON.stringify(keys),now))));
test('incoming duplicate and a simultaneous original do not create duplicate blocks',()=>{
 assert.deepEqual(plan([], [k,k]).add,[k]);
 assert.deepEqual(plan([block()], [k]),{remove:[],add:[]});
 assert.deepEqual(plan([evt()], [k]),{remove:[],add:[]});
 assert.equal(plan([block(),evt()],[k]).remove.length,1);
});
test('cancellation and move remove the block, preserving the original',()=>{
 assert.deepEqual(plan([evt(),block()],[]).remove.map(x=>x.key),[k]);
 const changes=plan([block()],[other]);assert.deepEqual(changes.add,[other]);assert.equal(changes.remove.length,1);
 assert.equal(plan([evt()],[]).remove.length,0);
});
test('private blocks do not bounce, declined or free events have no effect',()=>{
 const ignored=[block(),{...evt(),attendees:[{self:true,responseStatus:'declined'}]},{...evt(),transparency:'transparent'},{...evt(),status:'cancelled'}];
 assert.equal(relay.inspect(ignored,marker,now).busy.length,0);
 assert.equal(relay.inspect([evt(),evt()],marker,now).busy.length,1);
});
test('an edited or rescheduled block cannot be deleted',()=>{
 for(const change of [{summary:'Call'},{location:'home'},{recurrence:['weekly']},{attendees:[{}]},{start:evt(other).start},{organizer:{self:false}},{visibility:'default'}])
  assert.throws(()=>plan([{...block(),...change}],[]));
});
test('bad, stale or partial payloads fail closed',()=>{
 for(const data of ['null','bad','{}','[',JSON.stringify([other,'']),JSON.stringify([k.replaceAll('2026','2020')]),JSON.stringify(Array(201).fill(k))])assert.throws(()=>relay.parseState(data,now));
});
test('requires the correct sender, receiving server and aligned DMARC pass',()=>{
 const headers=[{name:'From',value:'Test <test@org.test>'},{name:'Authentication-Results',value:'mx.google.com; dkim=pass; dmarc=pass (p=none) header.from=org.test'}];
 assert.ok(relay.verified(headers,'test@org.test'));
 assert.ok(!relay.verified(headers,'other@org.test'));
 for(const value of ['mx.google.com; dmarc=fail header.from=org.test','mx.google.com; dkim=pass; dmarc=pass header.from=org.test.fake','unknown; dmarc=pass header.from=org.test'])assert.ok(!relay.verified([headers[0],{name:'Authentication-Results',value}],'test@org.test'));
});
test('a late announcement cannot restore a canceled interval or affect another pair',()=>{
 const config={tag:'pair1',peer:'test@org.test'};
 const data={}, props={getProperty:k=>data[k],setProperties:o=>Object.assign(data,o)};
 const b64=s=>Buffer.from(s).toString('base64');
 const messages={};
 function packet(id,tag,age,keys){
   messages[id]={id,payload:{mimeType:'text/plain',headers:[
     {name:'Subject',value:tag+'O '+relay.utc(now-age)},
     {name:'From',value:config.peer},
     {name:'Authentication-Results',value:'mx.google.com; dkim=pass; dmarc=pass header.from=org.test'}
   ],body:{data:b64('IMBA1:'+b64(JSON.stringify(keys))+':END')}}};
 }
 relay.Utilities={base64Decode:s=>Buffer.from(s,'base64'),base64DecodeWebSafe:s=>Buffer.from(s,'base64'),newBlob:b=>({getDataAsString:()=>b.toString()})};
 relay.Gmail={Users:{Messages:{list:()=>({messages:Object.values(messages)}),get:(_,id)=>messages[id]}}};
 packet('busy','pair1',30000,[k]);
 assert.deepEqual([...relay.receive(config,props,now)],[k]);
 packet('free','pair1',10000,[]);
 assert.deepEqual([...relay.receive(config,props,now)],[]);
 packet('late','pair1',20000,[k]);
 packet('other','pair2',1000,[other]);
 assert.deepEqual([...relay.receive(config,props,now)],[]);
 assert.equal(data.lastId,'free');
});
test('Power Automate receives exactly twenty UTC characters even between seconds',()=>{
 assert.equal(relay.utc(now+367),'2026-12-14T11:00:00Z');
 assert.equal(relay.utc(now+999).length,20);
});
test('parent domain must be explicitly pinned and both DKIM and DMARC must pass',()=>{
 const addr='test@school.org.test';
 const h=[{name:'From',value:addr},{name:'Authentication-Results',value:'mx.google.com; dkim=pass; dmarc=pass header.from=org.test'}];
 assert.ok(!relay.verified(h,addr));
 assert.ok(relay.verified(h,addr,'org.test'));
 h[1].value=h[1].value.replace('dkim=pass','dkim=fail');
 assert.ok(!relay.verified(h,addr,'org.test'));
});
test('Gmail advanced service may return an array of decoded bytes',()=>{
 const peer='test@org.test', data={};
 const p={getProperty:k=>data[k],setProperties:o=>Object.assign(data,o)};
 const raw='IMBA1:'+Buffer.from(JSON.stringify([k])).toString('base64')+':END';
 const payload={headers:[{name:'From',value:peer},{name:'Subject',value:'sampleO '+relay.utc(now)},
 {name:'Authentication-Results',value:'mx.google.com; dkim=pass; dmarc=pass header.from=org.test'}],mimeType:'text/plain',body:{data:[...Buffer.from(raw)]}};
 relay.Utilities={base64Decode:s=>Buffer.from(s,'base64'),newBlob:b=>({getDataAsString:()=>Buffer.from(b).toString()})};
 relay.Gmail={Users:{Messages:{list:()=>({messages:[{id:'one'}]}),get:()=>({payload})}}};
 assert.deepEqual([...relay.receive({tag:'sample',peer},p,now)],[k]);
});
