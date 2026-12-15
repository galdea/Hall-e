import {test} from 'node:test';
import assert from 'node:assert/strict';
import {DatabaseSync} from 'node:sqlite';
import {reconcile} from '../src/calendar-reconcile.mjs';

function setup(t) {
 const db = new DatabaseSync(':memory:');t.after(()=>db.close());
 db.exec(`CREATE TABLE calendar_sync_blocks(user_id TEXT NOT NULL,grant_id TEXT NOT NULL,event_id TEXT NOT NULL,start_at TEXT NOT NULL,end_at TEXT NOT NULL,etag TEXT NOT NULL,PRIMARY KEY(user_id,grant_id,event_id)); CREATE TABLE calendar_sync_intents(user_id TEXT NOT NULL,grant_id TEXT NOT NULL,start_at TEXT NOT NULL,end_at TEXT NOT NULL,request_id TEXT NOT NULL,state TEXT NOT NULL,PRIMARY KEY(user_id,grant_id,start_at,end_at))`);
 const binding = {prepare(sql){return {bind(...args){return {async all(){return {results:db.prepare(sql).all(...args)}},async run(){return db.prepare(sql).run(...args)}}}}}};
 const now=Date.now(),at=n=>new Date(now+n*60000).toISOString();
 const a={id:'g1',email:'ana@example.test',provider:'google'}, b={id:'g2',email:'ana@outlook.example.test',provider:'outlook'};
 const cfg={mode:'decline',marker:'a'.repeat(48),since:at(-20)};
 let seq=0,allowed=true,failDelete=false, failCreate=false;
 const read={g1:[],g2:[]},changes=[];
 const providers={
  async listEvents(g){return structuredClone(read[g.id])},
  async createBlock(g,data){if(failCreate)throw Error('retry');const event={id:`block-${++seq}`,start:data.start,end:data.end,marker:data.marker,safeBlock:true,etag:`v${seq}`};read[g.id].push(event);changes.push(['create',g.id,event.id]);return structuredClone(event)},
  async removeBlock(g,e){if(failDelete)throw Error('retry');read[g.id]=read[g.id].filter(v=>v.id!==e.id);changes.push(['remove',g.id,e.id])},
  async declineInvite(g,e){changes.push(['decline',g.id,e.id])}
 };
 const event=(id,start,end,extra={})=>({id,uid:id,start:at(start),end:at(end),status:'busy',etag:'1',created:at(-12),updated:at(-15),organizer:'other@example.test',...extra});
 const run=(config=cfg)=>reconcile({ACCOUNT_DB:binding},'owner',config,[a,b],providers,async()=>{if(!allowed)throw Error('lease_lost')});
 return {db,a,b,cfg,read,changes,providers,event,at,run,stop:()=>allowed=false,failDelete:v=>failDelete=v,failCreate:v=>failCreate=v};
}
test('a cancellation frees only the interval no longer needed, and the next sync is idempotent',async t=>{
 const x=setup(t);x.read.g1.push(x.event('meeting-1',60,120),x.event('meeting-2',60,90));
 assert.deepEqual(await x.run(),{created:2,removed:0,declined:0,attention:0});
 assert.deepEqual(await x.run(),{created:0,removed:0,declined:0,attention:0});
 x.read.g1=x.read.g1.filter(e=>e.id!=='meeting-1');
 assert.deepEqual(await x.run(),{created:0,removed:1,declined:0,attention:0});
 assert.deepEqual(x.read.g2.map(e=>[e.start,e.end]),[[x.at(60),x.at(90)]]);
 x.read.g1=[];assert.equal((await x.run()).removed,1);assert.equal(x.read.g2.length,0);
});
test('reschedule releases before creation and interrupted deletion retries safely',async t=>{
 const x=setup(t);x.read.g1.push(x.event('meeting',60,120));await x.run();
 x.read.g1=[x.event('meeting',180,240)];x.failDelete(true);
 await assert.rejects(x.run(),/calendar_release_incomplete/);assert.equal(x.read.g2.length,1);
 x.failDelete(false);assert.deepEqual(await x.run(),{created:1,removed:1,declined:0,attention:0});
 assert.deepEqual(x.changes.slice(-2).map(c=>c[0]),['remove','create']);
});
test('declines only a fresh unambiguous external invitation and protects old or recurring invitations',async t=>{
 const x=setup(t);x.read.g1.push(x.event('existing',60,120));
 x.read.g2.push(x.event('new',60,90,{status:'pending'}),x.event('recurring',60,90,{status:'pending',recurring:true}),x.event('internal',60,90,{status:'pending',organizer:x.a.email}),x.event('old',60,90,{status:'pending',created:x.at(-25)}));
 assert.deepEqual(await x.run(),{created:1,removed:0,declined:1,attention:3});
 assert.deepEqual(x.changes.filter(c=>c[0]==='decline'),[['decline','g2','new']]);
});
test('failed snapshot or expired lease never frees busy time',async t=>{
 const x=setup(t);x.read.g1.push(x.event('meeting',60,120));await x.run();x.read.g1=[];
 x.providers.listEvents=async g=>{if(g.id==='g2')throw Error('offline');return []};
 await assert.rejects(x.run(),/offline/);assert.equal(x.read.g2.length,1);
 x.providers.listEvents=async g=>structuredClone(x.read[g.id]);x.stop();
 await assert.rejects(x.run(),/lease_lost/);assert.equal(x.read.g2.length,1);
});
test('does not remove a changed block, and removal mode clears its own untouched blocks',async t=>{
 const x=setup(t);x.read.g1.push(x.event('meeting',60,120));await x.run();
 x.read.g2[0].etag='modified'; x.read.g1=[];
 assert.equal((await x.run()).removed,0);assert.equal(x.read.g2.length,1);
 await assert.rejects(x.run({...x.cfg,mode:'remove'}),/calendar_cleanup_needs_review/);
 x.read.g2[0].etag='v1';assert.equal((await x.run({...x.cfg,mode:'remove'})).removed,1);
});
test('recovers untouched block created before receipt was stored',async t=>{
 const x=setup(t);x.read.g1.push(x.event('meeting',60,120));
 x.read.g2.push({id:'orphan',start:x.at(60),end:x.at(120),etag:'receipt',marker:x.cfg.marker,safeBlock:true});
 assert.deepEqual(await x.run(),{created:0,removed:0,declined:0,attention:0});
 assert.equal(x.db.prepare('SELECT count(*) AS count FROM calendar_sync_blocks').get().count,1);
 x.read.g1=[];assert.equal((await x.run()).removed,1);
});

test('create retries reuse the same request ID and cancellation releases it for the next meeting',async t=>{
 const x=setup(t), ids=[];x.read.g1.push(x.event('meeting',60,120));
 const create=x.providers.createBlock;
 let fail=true;
 x.providers.createBlock=async(g,data)=>{ids.push(data.requestId);if(fail){fail=false;throw Error('lost before create')}return create(g,data)};
 await assert.rejects(x.run(),/lost before create/);await x.run();assert.equal(ids[0],ids[1]);
 x.read.g1=[];await x.run();x.read.g1.push(x.event('new-meeting',60,120));await x.run();
 assert.notEqual(ids[2],ids[1]);
});
test('two overlapping occurrences of the same recurring UID remain separately protected',async t=>{
 const x=setup(t),uid='recurring-series';
 x.read.g1.push(x.event('one',60,180,{uid,recurring:true}));
 x.read.g2.push(x.event('two',120,240,{uid,recurring:true}));
 assert.equal((await x.run()).created,2);
 assert.equal(x.read.g1.filter(e=>e.marker).length,1);assert.equal(x.read.g2.filter(e=>e.marker).length,1);
});
test('unknown all-day busy times halt reconciliation before any writes',async t=>{
 const x=setup(t);x.read.g1.push(x.event('known',60,120));x.read.g2.push({id:'all-day',status:'busy',start:null,end:null});
 await assert.rejects(x.run(),/calendar_incomplete_snapshot/);assert.equal(x.changes.length,0);
});

test('lost deletion response recovers before rebooking the identical slot',async t=>{
 const x=setup(t),ids=[],create=x.providers.createBlock,remove=x.providers.removeBlock;
 x.providers.createBlock=async(g,data)=>{ids.push(data.requestId);return create(g,data)};
 x.read.g1.push(x.event('meeting',60,120));await x.run();x.read.g1=[];
 let lost=true;x.providers.removeBlock=async(g,e)=>{await remove(g,e);if(lost){lost=false;throw Error('lost response')}};
 await assert.rejects(x.run(),/calendar_release_incomplete/);assert.equal(x.read.g2.length,0);
 x.read.g1.push(x.event('replacement',60,120));await x.run();
 assert.equal(ids.length,2);assert.notEqual(ids[0],ids[1]);assert.equal(x.read.g2.length,1);
});

for (const [source,target] of [['g1','g2'],['g2','g1']]) {
 test(source+' extension of a shared event protects the extra time until cancellation',async t=>{
  const {read,event,run,at}=setup(t);
  read[source]=[event('meeting',60,150)];
  read[target]=[event('other-id',60,120,{uid:'meeting'})];
  const first=await run();
  assert.equal(first.created,1);
  assert.equal(read[target].find(e=>e.marker)?.end,at(150));
  assert.equal((await run()).created,0);
  read[source][0].status='free';
  await run();
  assert.equal(read[target].length,1);
  assert.equal(read[target][0].id,'other-id');
  assert.equal(read[source].find(e=>e.marker)?.end,at(120));
  read[target]=[];
  await run();
  assert.ok(!read[source].some(e=>e.marker));
 });
 test(source+' cancelling one overlapping event preserves only the other busy interval',async t=>{
  const {read,event,run,at}=setup(t);
  read[source]=[event('early',60,120),event('late',90,150)];
  await run();
  read[source].shift();
  await run();
  assert.deepEqual(read[target].map(e=>[e.start,e.end]),[[at(90),at(150)]]);
  read[source]=[];
  await run();
  assert.deepEqual(read[target],[]);
 });
}
