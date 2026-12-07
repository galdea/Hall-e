import {test} from 'node:test';
import assert from 'node:assert/strict';
import {transcriptCopyAvailable,copyTranscript,shareMarkdownAvailable,shareMarkdown,data} from '../src/model.mjs';

// The transcript text itself never enters the WebView: these cover only the
// decision to offer the buttons and the message that asks native to do the work.
test.beforeEach(() => {
  data.hallEAccount = {signedIn:true, needsSignIn:false, scope:'test-owner'};
  data.preview = false;
  data.staging = false;
});

test('Compartir .md and Copiar transcripción are offered for both local and synced cloud transcripts',()=>{
  assert.equal(shareMarkdownAvailable({id:'m',hasPhoneTranscriptText:true}),true);
  assert.equal(shareMarkdownAvailable({id:'m',hasAccountTranscript:true}),true);
  assert.equal(shareMarkdownAvailable({id:'m',hasTranscript:true}),true);
  assert.equal(transcriptCopyAvailable({id:'m',hasPhoneTranscriptText:true}),true);
  assert.equal(transcriptCopyAvailable({id:'m',hasAccountTranscript:true}),true);
  // Queued but not yet written: there is nothing to share or copy.
  assert.equal(shareMarkdownAvailable({id:'m',hasPhoneTranscriptJob:true}),false);
  assert.equal(transcriptCopyAvailable({id:'m',hasPhoneTranscriptJob:true}),false);
  assert.equal(shareMarkdownAvailable({id:'m'}),false);
  assert.equal(shareMarkdownAvailable(null),false);
});

test('the browser preview and a signed-out owner do not offer sharing, while staging does',()=>{
  const meeting = {id:'m',hasPhoneTranscriptText:true};
  data.preview = true;
  assert.equal(shareMarkdownAvailable(meeting),false);
  assert.equal(transcriptCopyAvailable(meeting),false);
  data.preview = false; data.staging = true;
  assert.equal(shareMarkdownAvailable(meeting),true);
  assert.equal(transcriptCopyAvailable(meeting),true);
  data.staging = false; data.hallEAccount = {signedIn:false};
  assert.equal(shareMarkdownAvailable(meeting),false);
  assert.equal(transcriptCopyAvailable(meeting),false);
});

test('tapping Compartir .md or Copiar asks native and unavailable transcripts send nothing',()=>{
  const sent=[];
  globalThis.HallENative={dispatch:(action,payload)=>sent.push([action,JSON.parse(payload)])};
  shareMarkdown({id:'meeting-1',hasTranscript:true});
  copyTranscript({id:'meeting-1',hasPhoneTranscriptText:true});
  assert.deepEqual(sent,[['shareMarkdown',{id:'meeting-1'}],['copyTranscript',{id:'meeting-1'}]]);
  shareMarkdown({id:'meeting-2'});
  copyTranscript({id:'meeting-2'});
  assert.equal(sent.length,2,'a meeting with no transcript must not dispatch');
  shareMarkdown(undefined);
  copyTranscript(undefined);
  assert.equal(sent.length,2);
  delete globalThis.HallENative;
});
