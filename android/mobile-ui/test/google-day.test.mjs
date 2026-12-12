import test from 'node:test';
import assert from 'node:assert/strict';
import {
  data, ui, navigate, selectDate, movePeriod, setView, meetingsFor,
  googleEventAvailable, openGoogleEvent, openAccountCalendar
} from '../src/model.mjs';

// These native journeys start after the Imba-Context owner has signed in.
test.beforeEach(() => { data.hallEAccount = {signedIn:true, needsSignIn:false, scope:'test-owner'}; });

test('an explicit date selection reveals the Google event action for that agenda', t => {
  const calls = [];
  globalThis.HallENative = { dispatch: (action, payload) => calls.push([action, JSON.parse(payload)]) };
  t.after(() => { delete globalThis.HallENative; });

  const populated = '2026-12-06';
  const empty = '2026-12-07';
  data.meetings = [{ id: 'local', date: populated }];
  data.preview = false;
  navigate('calendar');
  assert.equal(googleEventAvailable(), false);
  openGoogleEvent();
  assert.deepEqual(calls, []);

  for (const [day, expectedMeetings] of [[populated, 1], [empty, 0]]) {
    selectDate(day);
    assert.equal(ui.date, day);
    assert.equal(meetingsFor(day).length, expectedMeetings);
    assert.equal(googleEventAvailable(), true);
    assert.deepEqual(calls, [], 'selecting a date never opens or creates an event');
    openGoogleEvent();
    assert.deepEqual(calls.splice(0), [['createGoogleEvent', { date: day }]]);
  }

  openAccountCalendar();
  assert.deepEqual(calls.splice(0), [['accountCalendar', { date: empty, selectedDay: true }]]);
  movePeriod(1);
  assert.equal(googleEventAvailable(), false);
  selectDate(ui.date);
  setView('week');
  assert.equal(googleEventAvailable(), false);
  selectDate(ui.date);
  navigate('home');
  navigate('calendar');
  assert.equal(googleEventAvailable(), false);

  data.preview = true;
  calls.length = 0;
  selectDate(populated);
  assert.equal(googleEventAvailable(), false);
  openGoogleEvent();
  assert.deepEqual(calls, []);
});
