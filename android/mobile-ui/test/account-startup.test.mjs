import test from 'node:test';
import assert from 'node:assert/strict';
import {
  accountState, beginSchedule, data, openAccounts, nativeResult, navigate, openGoogleEvent, openMeeting,
  quickRecord, receive, remoteCalendar, selectDate, send, statusText, ui
} from '../src/model.mjs';

test('native sign-in gates new actions and a changed owner discards the previous agenda selection', t => {
  const calls = [];
  globalThis.HallENative = {dispatch: (action, json) => calls.push([action, JSON.parse(json)])};
  t.after(() => { delete globalThis.HallENative; });
  assert.equal(accountState(), 'loading');
  receive({hallEAccount:{signedIn:false, needsSignIn:true}});
  assert.equal(accountState(), 'signedOut');
  navigate('calendar'); quickRecord(); selectDate('2027-02-12'); beginSchedule(); openGoogleEvent();
  send('createGoogleEvent', {date:'2027-02-12'});
  assert.deepEqual(calls, []);
  openAccounts();
  assert.deepEqual(calls.shift(), ['manageHallEAccount', {}]);

  receive({hallEAccount:{scope:'owner-a', signedIn:true, needsSignIn:false}, meetings:[], calendarAccounts:[{email:'a@example.test'}]});
  openAccounts();
  assert.deepEqual(calls.splice(0), [['manageHallEAccount', {}]], 'the signed-in accounts entry opens the same native manager');
  navigate('calendar'); selectDate('2027-02-12'); beginSchedule(); openGoogleEvent();
  assert.deepEqual(calls.splice(0), [
    ['beginAccountSchedule', {date:'2027-02-12'}], ['createGoogleEvent', {date:'2027-02-12'}]
  ]);
  const accountRow = {id:'account-meeting:local-id', accountMeeting:true, calendar:true, status:'DRAFT', syncState:'pending'};
  openMeeting(accountRow);
  assert.deepEqual(calls.splice(0), [['openAccountMeeting', {id:'account-meeting:local-id'}]]);
  ui.pendingDelete = {id:'previous-owner'};
  assert.equal(remoteCalendar(accountRow), true);
  assert.equal(statusText(accountRow), 'Pendiente de sincronizar');
  // In sync is the normal state of an account meeting: it carries no status line (Grafito smell cleanup).
  assert.equal(statusText({...accountRow,syncState:'confirmed'}), '');
  assert.equal(statusText({...accountRow,syncState:'conflict'}), 'Conflicto por resolver');
  receive({hallEAccount:{scope:'owner-b', signedIn:false, needsSignIn:false}});
  assert.equal(accountState(), 'ready', 'secure cached owner can keep using the app while offline');
  assert.equal(ui.page, 'home');
  assert.equal(ui.eventActionDay, null);
  assert.equal(ui.pendingDelete, null);
  assert.equal(ui.detailId, null);
  assert.deepEqual(data.calendarAccounts, []);

  receive({hallEAccount:{needsSignIn:true,signedIn:false}, active:{id:'rec',status:'RECORDING'}});
  nativeResult({message:'Old private meeting title'});
  assert.equal(ui.message, '');
  send('stop', {id:'other'}); send('stop', {id:'rec'});
  assert.deepEqual(calls, [['stop',{id:'rec'}]]);
});

test('incomplete cloud schedules never advertise a free day and distinguish cached and partial results', async () => {
  const {agendaReadable, cloudAgendaNotice, cloudAgendaRetry} = await import('../src/model.mjs');
  receive({hallEAccount:{scope:'owner',signedIn:true,needsSignIn:false}, agenda:{state:'ok'}, accountAgendaState:'ready', remoteAgendaState:'ready'});
  assert.equal(agendaReadable(), true);
  receive({remoteAgendaState:'partial'});
  assert.match(cloudAgendaNotice(), /Algunos calendarios de Google/);
  assert.equal(agendaReadable(), false);
  assert.equal(cloudAgendaRetry(), true);
  receive({remoteAgendaState:'ready', accountAgendaState:'stale'});
  assert.match(cloudAgendaNotice(), /guardadas en el teléfono/);
  assert.equal(agendaReadable(), false);
  receive({accountAgendaState:'loading'});
  assert.equal(cloudAgendaRetry(), false);
});
