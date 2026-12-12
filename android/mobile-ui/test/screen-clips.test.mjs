import test from 'node:test';
import assert from 'node:assert/strict';
import { data, ui, nativeResult, openMeeting } from '../src/model.mjs';

// These native journeys start after the Imba-Context owner has signed in.
test.beforeEach(() => { data.hallEAccount = {signedIn:true, needsSignIn:false, scope:'test-owner'}; });

test('only a locally opened meeting can display its own screen clips', () => {
  const sent = [];
  globalThis.HallENative = {dispatch(action, json) { sent.push([action, JSON.parse(json)]); }};
  try {
    const first = {id: 'first', status: 'RECORDED'};
    const second = {id: 'second', status: 'RECORDED'};
    openMeeting(first);
    openMeeting(second);
    assert.deepEqual(sent, [['screenClips', {id: first.id}], ['screenClips', {id: second.id}]]);
    nativeResult({screenClips: {id: first.id, count: 7}});
    assert.equal(ui.screenClipCount, 0);
    nativeResult({screenClips: {id: second.id, count: 2}});
    assert.equal(ui.screenClipCount, 2);

    openMeeting({id: 'device-calendar-event', calendar: true, status: 'DRAFT'});
    openMeeting({id: 'recording', status: 'RECORDING'});
    data.preview = true;
    openMeeting(first);
    assert.equal(ui.screenClipCount, 0);
    assert.equal(sent.length, 2);
  } finally {
    delete globalThis.HallENative;
    data.preview = false;
  }
});
