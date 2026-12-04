import {test} from 'node:test';
import assert from 'node:assert/strict';
import {transcriptCopyAvailable,copyTranscript,data} from '../src/model.mjs';

// The transcript text itself never enters the WebView: these cover only the
// decision to offer the button and the message that asks native to do the work.
test.beforeEach(() => {
  data.hallEAccount = {signedIn:true, needsSignIn:false, scope:'test-owner'};
  data.preview = false;
  data.staging = false;
});

test('Copiar transcripción is offered only for a transcript this phone already holds',()=>{
  assert.equal(transcriptCopyAvailable({id:'m',hasPhoneTranscriptText:true}),true);
  // Queued but not yet written: there is nothing to copy.
  assert.equal(transcriptCopyAvailable({id:'m',hasPhoneTranscriptJob:true}),false);
  assert.equal(transcriptCopyAvailable({id:'m'}),false);
  assert.equal(transcriptCopyAvailable(null),false);
});

test('the browser preview, staging and a signed-out owner do not offer it',()=>{
  const meeting = {id:'m',hasPhoneTranscriptText:true};
  data.preview = true;
  assert.equal(transcriptCopyAvailable(meeting),false);
  data.preview = false; data.staging = true;
  assert.equal(transcriptCopyAvailable(meeting),false);
  data.staging = false; data.hallEAccount = {signedIn:false};
  assert.equal(transcriptCopyAvailable(meeting),false);
});

test('a tap asks native for the copy and an unavailable transcript sends nothing',()=>{
  const sent=[];
  globalThis.HallENative={dispatch:(action,payload)=>sent.push([action,JSON.parse(payload)])};
  copyTranscript({id:'meeting-1',hasPhoneTranscriptText:true});
  assert.deepEqual(sent,[['copyTranscript',{id:'meeting-1'}]]);
  copyTranscript({id:'meeting-2'});
  assert.equal(sent.length,1,'a meeting with no local transcript must not dispatch');
  copyTranscript(undefined);
  assert.equal(sent.length,1);
  delete globalThis.HallENative;
});
