import {test} from 'node:test';
import assert from 'node:assert/strict';
import {transcriptCopyAvailable,copyTranscript,shareMarkdownAvailable,shareMarkdown,saveMarkdownAvailable,saveMarkdown,shareLinkAvailable,shareLink,shareAny,statusText,can,openCapture,data} from '../src/model.mjs';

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

test('audio-pruned transcribed meetings show Spanish cue, hide Play/Share Audio, and keep 1-tap Compartir .md working',()=>{
  const sent=[];
  globalThis.HallENative={dispatch:(action,payload)=>sent.push([action,JSON.parse(payload)])};
  const pruned={
    id:'phone-pruned-1',
    title:'Reunión cliente',
    status:'RECORDED',
    hasAudio:false,
    audioAutoDeleted:true,
    hasTranscript:true,
    hasAccountTranscript:true,
    actions:['DELETE'],
  };
  assert.equal(statusText(pruned),'Transcripción guardada · audio eliminado automáticamente');
  assert.equal(can(pruned,'PLAY'),false);
  assert.equal(can(pruned,'SHARE_AUDIO'),false);
  assert.equal(can(pruned,'DELETE'),true);
  assert.equal(shareMarkdownAvailable(pruned),true);
  assert.equal(transcriptCopyAvailable(pruned),true);
  shareMarkdown(pruned);
  openCapture(pruned);
  assert.deepEqual(sent,[
    ['shareMarkdown',{id:'phone-pruned-1'}],
    ['openTranscript',{id:'phone-pruned-1'}],
  ]);
  delete globalThis.HallENative;
});

test('Mac-recorded account meetings expose status and 1-tap Compartir .md directly on Orbita rows',()=>{
  const sent=[];
  globalThis.HallENative={dispatch:(action,payload)=>sent.push([action,JSON.parse(payload)])};
  const macMeeting={
    id:'account-meeting:11111111-1111-1111-1111-111111111111',
    accountMeeting:true,
    capture:true,
    syncState:'confirmed',
    hasAccountTranscript:true,
    hasTranscript:true,
    accountAudioState:'Transcripción lista · Imba-Context',
  };
  assert.equal(statusText(macMeeting),'Transcripción lista · Imba-Context');
  assert.equal(shareMarkdownAvailable(macMeeting),true);
  shareMarkdown(macMeeting);
  assert.deepEqual(sent,[['shareMarkdown',{id:'account-meeting:11111111-1111-1111-1111-111111111111'}]]);
  const transcribing={
    id:'account-meeting:22222222-2222-2222-2222-222222222222',
    accountMeeting:true,
    capture:true,
    syncState:'confirmed',
    transcribingInCloud:true,
    hasAccountTranscript:false,
    hasTranscript:false,
  };
  assert.equal(statusText(transcribing),'Transcribiendo en tu cuenta…');
  assert.equal(shareMarkdownAvailable(transcribing),false);
  delete globalThis.HallENative;
});

test('Guardar .md and Compartir enlace follow HAL-11 UX-R1 rules without silent publishing',()=>{
  const sent=[];
  globalThis.HallENative={dispatch:(action,payload)=>sent.push([action,JSON.parse(payload)])};
  data.hallEAccount={signedIn:true,needsSignIn:false,scope:'test-owner',shareLinks:true};
  const localOnly={id:'local-1',hasPhoneTranscriptText:true,hasTranscript:true,hasAccountTranscript:false,actions:['PLAY']};
  assert.equal(saveMarkdownAvailable(localOnly),true);
  assert.equal(shareLinkAvailable(localOnly),false,'local-only recording must never offer Compartir enlace');
  assert.equal(shareAny(localOnly),true);
  saveMarkdown(localOnly);
  shareLink(localOnly);
  assert.deepEqual(sent,[['saveMarkdown',{id:'local-1'}]]);

  const synced={id:'synced-1',hasTranscript:true,hasAccountTranscript:true};
  assert.equal(shareLinkAvailable(synced),true);
  shareLink(synced);
  assert.deepEqual(sent.at(-1),['shareLink',{id:'synced-1'}]);

  data.hallEAccount={signedIn:true,needsSignIn:false,scope:'test-owner',shareLinks:false};
  assert.equal(shareLinkAvailable(synced),false);
  data.hallEAccount={signedIn:true,needsSignIn:false,scope:'test-owner',shareLinks:true};
  data.preview=true;
  assert.equal(shareLinkAvailable(synced),false);
  assert.equal(saveMarkdownAvailable(synced),false);
  delete globalThis.HallENative;
});
