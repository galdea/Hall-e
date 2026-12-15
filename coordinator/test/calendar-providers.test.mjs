import test from "node:test";
import assert from "node:assert/strict";
import {listEvents,createBlock,removeBlock,declineInvite,watchCalendar,stopWatch,renewWatch} from "../src/calendar-providers.mjs";
const g={provider:"google",accessToken:"token",email:"me@example.test"};
const o={...g,provider:"outlook"};
const from="2026-12-14T08:00:00.000Z",to="2026-12-14T09:00:00.000Z";
const marker="marker-1234567890123456789012", id="1bba1234567890123456";
const google={id,etag:'"v1"',summary:"Ocupado",visibility:"private",transparency:"opaque",organizer:{self:true,email:g.email},start:{dateTime:from},end:{dateTime:to},extendedProperties:{private:{imbaBusy:marker}}};
const graph={id:"abc",iCalUId:"uid",type:"singleInstance","@odata.etag":'W/"v1"',subject:"Ocupado",sensitivity:"private",showAs:"busy",isOrganizer:true,isAllDay:false,start:{dateTime:"2026-12-14T08:00:00",timeZone:"UTC"},end:{dateTime:"2026-12-14T09:00:00",timeZone:"UTC"},singleValueExtendedProperties:[{id:"String {dab9f0ea-b192-4d11-85fb-14588cecc528} Name ImbaBusy",value:marker}]};
function mock(handler) {
 const original=globalThis.fetch,calls=[];
 globalThis.fetch=async(url,opts)=>{ assert.equal(opts.redirect,"manual"); calls.push({url:String(url),...opts});return handler(String(url),opts,calls.length); };
 return {calls,restore(){globalThis.fetch=original}};
}
function response(value,status=200) {return new Response(value === null ? null : JSON.stringify(value),{status,headers:{"content-type":"application/json"}})}
test("Google pagination and safe conditional deletion reject changed events",async()=>{
 const m=mock((url,opts,n)=>n===1?response({items:[google],nextPageToken:"next"}):n===2?response({items:[]}):n===3?response(google):response(null,204));
 try{
  const events=await listEvents(g,from,to);assert.equal(events.length,1);assert.equal(events[0].safeBlock,true);
  assert.match(m.calls[1].url,/pageToken=next/);
  await removeBlock(g,events[0]);assert.equal(m.calls[3].headers["if-match"],'"v1"');
  assert.equal(m.calls[3].method,"DELETE");
 }finally{m.restore()}
 const bad=mock(()=>response({...google,etag:'"v2"'}));
 try{await assert.rejects(removeBlock(g,{id,etag:'"v1"',marker,safeBlock:true,start:from,end:to}),/calendar_event_changed/);assert.equal(bad.calls.length,1)}finally{bad.restore()}
});
test("Outlook uses UTC, rejects non-UTC, creates safe private blocks and follows only Graph pages",async()=>{
 const m=mock((url,opts,n)=>n===1?response({value:[graph],"@odata.nextLink":"https://graph.microsoft.com/v1.0/me/calendarView?skip=1"}):n===2?response({value:[]}):n===3?response({id:"abc"},201):response(graph));
 try{
  const rows=await listEvents(o,from,to);assert.equal(rows[0].safeBlock,true);assert.equal(rows[0].start,from);
  assert.match(m.calls[0].headers.prefer,/UTC/);
  const created=await createBlock(o,{start:from,end:to,marker,requestId:"aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"});
  assert.equal(created.marker,marker);assert.equal(JSON.parse(m.calls[2].body).sensitivity,"private");
  assert.equal(JSON.parse(m.calls[2].body).transactionId,"aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa");
 }finally{m.restore()}
 const other=mock(()=>response({value:[],"@odata.nextLink":"https://evil.example/v1.0/me/calendarView"}));
 try{await assert.rejects(listEvents(o,from,to),/invalid_calendar_page/);assert.equal(other.calls.length,1)}finally{other.restore()}
 const zone=mock(()=>response({value:[{...graph,start:{dateTime:"2026-12-14T08:00:00",timeZone:"Pacific Standard Time"}}]}));
 try{await assert.rejects(listEvents(o,from,to),/calendar_timezone_unavailable/)}finally{zone.restore()}
});
test("RSVP change is conditional in Google and guarded in Outlook",async()=>{
 const invitation={...google,id:"inv",summary:"Meeting",iCalUID:"uid",organizer:{email:"other@example.test"},attendees:[{self:true,email:g.email,responseStatus:"needsAction"}]};
 const m=mock((url,opts,n)=>n===1?response({items:[invitation]}):n===2?response(invitation):response(invitation));
 try{const [e]=await listEvents(g,from,to);assert.equal(e.status,"pending");await declineInvite(g,e);assert.equal(m.calls[2].headers["if-match"],'"v1"');assert.equal(JSON.parse(m.calls[2].body).attendees[0].responseStatus,"declined")}finally{m.restore()}
 const pending={...graph,subject:"Meeting",isOrganizer:false,organizer:{emailAddress:{address:"other@example.test"}},responseStatus:{response:"notResponded"}};
 const a=mock(()=>response(pending));
 try {await assert.rejects(declineInvite(o,{id:"abc",etag:'W/"v1"',uid:"uid",status:"pending",start:from,end:to,organizer:"other@example.test",recurring:false}),/conditional_decline_unsupported/);assert.equal(a.calls.length,1)}finally{a.restore()}
 const enabled=mock((url,opts,n)=>n===1?response(pending):response(null,202));
 try {await declineInvite({...o,allowUnverifiedConditionalDecline:true},{id:"abc",etag:'W/"v1"',uid:"uid",status:"pending",start:from,end:to,organizer:"other@example.test",recurring:false});
 assert.equal(enabled.calls[1].headers["if-match"],'W/"v1"');assert.equal(JSON.parse(enabled.calls[1].body).sendResponse,true)}finally{enabled.restore()}
});
test("provider watch and stop validate responses",async()=>{
 const expiresAt="2030-01-01T00:00:00.000Z",args={url:"https://example.test/hook",secret:marker,id:"watch-id",expiresAt};
 const m=mock((url,opts,n)=>n===1?response({id:args.id,resourceId:"resource",expiration:String(Date.parse(expiresAt))}):response(null,204));
 try{const watch=await watchCalendar(g,args);await stopWatch(g,watch);assert.equal(watch.resourceId,"resource");assert.equal(JSON.parse(m.calls[1].body).resourceId,"resource")}finally{m.restore()}
 const n=mock((url,opts,n)=>n===1?response({id:"subscription",resource:"/me/events",expirationDateTime:expiresAt},201):response(null,204));
 try{const watch=await watchCalendar(o,args);await stopWatch(o,watch);assert.equal(n.calls[1].method,"DELETE")}finally{n.restore()}
});

test("Outlook subscription renewal preserves the existing resource",async()=>{
 const expiresAt="2030-01-01T00:00:00.000Z";
 const m=mock(()=>response({id:"subscription",resource:"/me/events",expirationDateTime:expiresAt}));
 try {
  const watch=await renewWatch(o,{id:"subscription",resourceId:"/me/events"},expiresAt);
  assert.equal(watch.expiresAt,expiresAt);
  assert.equal(m.calls[0].method,"PATCH");
  assert.equal(JSON.parse(m.calls[0].body).expirationDateTime,expiresAt);
  await assert.rejects(renewWatch(g,{id:"id",resourceId:"resource"},expiresAt),/invalid_calendar_watch/);
 } finally {m.restore()}
});
test("Google retry after a duplicate insert confirms marker, time, and ownership",async()=>{
 const requestId="1234567890123456", created={...google,id:"1bba"+requestId};
 const m=mock((url,opts,n)=>n===1?response({error:"already exists"},409):response(created));
 try {
  const out=await createBlock(g,{start:from,end:to,marker,requestId});
  assert.equal(out.id,created.id);assert.equal(m.calls.length,2);
 } finally {m.restore()}
 const bad=mock((url,opts,n)=>n===1?response({error:"already exists"},409):response({...created,summary:"Changed"}));
 try {
  await assert.rejects(createBlock(g,{start:from,end:to,marker,requestId}),/unsafe_calendar_create/);
 } finally {bad.restore()}
});

test("all-day is excluded while missing timed events fail closed and Google opaque may be omitted",async()=>{
 const m=mock(()=>response({items:[{...google,start:{date:"2026-12-14"},end:{date:"2026-12-15"}},
                                  {...google,id:"1bba987654321",transparency:undefined}]}));
 try {const [allDay,block]=await listEvents(g,from,to);assert.equal(allDay.status,"excluded");assert.equal(block.safeBlock,true)} finally {m.restore()}
 const n=mock(()=>response({value:[{...graph,isAllDay:true}]}));
 try {const [allDay]=await listEvents(o,from,to);assert.equal(allDay.status,"excluded")} finally {n.restore()}
 const missing=mock(()=>response({items:[{...google,start:undefined}]}));
 try {await assert.rejects(listEvents(g,from,to),/invalid_calendar_response/)} finally {missing.restore()}
 const reversed=mock(()=>response({items:[{...google,start:{dateTime:to},end:{dateTime:from}}]}));
 try {await assert.rejects(listEvents(g,from,to),/invalid_calendar_response/)} finally {reversed.restore()}
});
test("Google channel stop accepts an empty HTTP 200 without decoding JSON",async()=>{
 const m=mock(()=>new Response(null,{status:200}));
 try{
  assert.equal(await stopWatch(g,{id:"channel",resourceId:"calendar"}),null);
  assert.equal(m.calls[0].url,"https://www.googleapis.com/calendar/v3/channels/stop");
 }finally{m.restore()}
});

test("Outlook reads plain text on calendarView and event checks and rejects changed notes",async()=>{
 const m=mock((url,opts,n)=>{
  const item={...graph,body:{contentType:"text",content:n===2?"Owner note":""}};
  return response(n===1?{value:[item]}:item);
 });
 try{
  const [block]=await listEvents(o,from,to);
  await assert.rejects(removeBlock(o,block),/calendar_event_changed/);
  assert.equal(m.calls.length,2);
  for(const request of m.calls)assert.match(request.headers.prefer,/outlook.body-content-type="text"/);
 }finally{m.restore()}
});
