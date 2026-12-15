import test from 'node:test';
import assert from 'node:assert/strict';
import {
  calendarSignalLabel,
  contextBadgeLabel,
  data,
  leaveSharedProject,
  localSharedProjectsPreview,
  meetingVisibilityFor,
  nativeResult,
  openSharedProject,
  receive,
  sharedProjectsEnabled,
  toggleMeetingPrivateOverride,
  toggleProjectAutoShare,
  toggleSharedProjectsPreview,
  ui,
} from '../src/model.mjs';

test.beforeEach(() => {
  data.hallEAccount = { signedIn: true, needsSignIn: false, scope: 'test-owner' };
  data.sharedProjectsServerEnabled = false;
  data.localSharedProjectsPreview = false;
  data.sharedProjectsEnabled = false;
  data.sharedProject = null;
  data.meetingVisibility = null;
  ui.page = 'home';
  ui.sharedProjectId = null;
});

test('sharedProjects is OFF by default and local preview toggle enables it cleanly', () => {
  const sent = [];
  globalThis.HallENative = { dispatch: (action, raw) => sent.push([action, JSON.parse(raw)]) };
  try {
    receive({
      hallEAccount: { signedIn: true, needsSignIn: false, scope: 'test-owner' },
      sharedProjectsServerEnabled: false,
      localSharedProjectsPreview: false,
      sharedProjectsEnabled: false,
    });
    assert.equal(sharedProjectsEnabled(), false);
    assert.equal(localSharedProjectsPreview(), false);

    toggleSharedProjectsPreview();
    assert.equal(localSharedProjectsPreview(), true);
    assert.equal(sharedProjectsEnabled(), true);
    assert.deepEqual(sent.at(-1), ['toggleSharedProjectsPreview', { enabled: true }]);

    toggleSharedProjectsPreview();
    assert.equal(localSharedProjectsPreview(), false);
    assert.equal(sharedProjectsEnabled(), false);
    assert.deepEqual(sent.at(-1), ['toggleSharedProjectsPreview', { enabled: false }]);
  } finally {
    delete globalThis.HallENative;
  }
});

test('epistemic badges, calendar signal labels, and 1-tap private override dispatch expected payloads', () => {
  assert.equal(contextBadgeLabel('stakeholder_interview'), 'Entrevista');
  assert.equal(contextBadgeLabel('technical_decision'), 'Decisión');
  assert.equal(contextBadgeLabel('technical_evidence'), 'Evidencia técnica · GitHub');
  assert.equal(calendarSignalLabel('internal'), 'Interna');
  assert.equal(calendarSignalLabel('external'), 'Externa');

  const sent = [];
  globalThis.HallENative = { dispatch: (action, raw) => sent.push([action, JSON.parse(raw)]) };
  try {
    receive({
      hallEAccount: { signedIn: true, needsSignIn: false, scope: 'test-owner' },
      sharedProjectsEnabled: true,
    });
    const meeting = {
      id: 'ABCDEF12-3456-7890-ABCD-EF1234567890',
      accountProject: 'proj-1',
      visibilityMode: 'project_shared',
      audienceNature: 'external',
    };
    assert.equal(meetingVisibilityFor(meeting).audienceNature, 'external');
    toggleMeetingPrivateOverride(meeting);
    assert.deepEqual(sent.at(-1), [
      'sharedProjectSetVisibility',
      {
        projectId: 'proj-1',
        meetingId: 'abcdef12-3456-7890-abcd-ef1234567890',
        visibilityMode: 'private_override',
      },
    ]);

    openSharedProject({ id: 'proj-1', name: 'Proyecto Prueba' });
    assert.equal(ui.page, 'sharedProject');
    assert.deepEqual(sent.at(-1), ['sharedProjectLoad', { projectId: 'proj-1', ownerUserId: null }]);

    nativeResult({
      sharedProject: {
        projectId: 'proj-1',
        role: 'member',
        autoShare: { autoShareProjectMeetings: false },
        memberships: [],
        items: [],
      },
    });
    toggleProjectAutoShare();
    assert.deepEqual(sent.at(-1), [
      'sharedProjectSetAutoShare',
      { projectId: 'proj-1', autoShareProjectMeetings: true, ownerUserId: null },
    ]);

    leaveSharedProject();
    assert.deepEqual(sent.at(-1), ['sharedProjectLeave', { projectId: 'proj-1', ownerUserId: null }]);
    nativeResult({ sharedProjectPurged: { projectId: 'proj-1' } });
    assert.equal(ui.page, 'projects');
  } finally {
    delete globalThis.HallENative;
  }
});

test('meeting visibility matches the recording id the row carries, not only the resolved meeting', () => {
  const recordingId = 'ABCDEF12-3456-7890-ABCD-EF1234567890';
  const meeting = { id: recordingId, accountProject: 'proj-1' };

  // The bridge resolves a phone recording to its account meeting and answers with both ids.
  data.meetingVisibility = {
    projectId: 'proj-1',
    meetingId: '11111111-2222-3333-4444-555555555555',
    rawMeetingId: recordingId.toLowerCase(),
    visibilityMode: 'private_override',
    audienceNature: 'internal',
  };
  assert.equal(meetingVisibilityFor(meeting).visibilityMode, 'private_override');

  // A state for a different recording must not leak onto this row.
  data.meetingVisibility = {
    projectId: 'proj-1',
    meetingId: '11111111-2222-3333-4444-555555555555',
    rawMeetingId: '99999999-2222-3333-4444-555555555555',
    visibilityMode: 'private_override',
    audienceNature: 'internal',
  };
  assert.equal(meetingVisibilityFor(meeting).visibilityMode, 'private_draft');

  // An optimistic local write knows only the id it sent, and still matches.
  data.meetingVisibility = {
    projectId: 'proj-1',
    meetingId: recordingId.toLowerCase(),
    visibilityMode: 'project_shared',
    audienceNature: 'unknown',
  };
  assert.equal(meetingVisibilityFor(meeting).visibilityMode, 'project_shared');
});

test('sharing controls follow the resolved role and scope', async () => {
  const { canInvite, canContribute } = await import('../src/model.mjs');
  assert.equal(canInvite({}), false);
  assert.equal(canContribute({role:'guest'}), false);
  assert.equal(canContribute({role:'member'}), true);
  assert.equal(canInvite({role:'member',historicalScope:'full_project'}), false);
  assert.equal(canInvite({role:'admin',historicalScope:'from_join'}), false);
  assert.equal(canInvite({role:'admin',historicalScope:'full_project'}), true);
  assert.equal(canInvite({role:'owner'}), true);
});

test('the recipient can accept an addressed invitation directly and stale project replies stay out of view', async () => {
  const { acceptInboxInvitation } = await import('../src/model.mjs');
  const sent=[];
  globalThis.HallENative={dispatch:(action,body)=>sent.push([action,JSON.parse(body)])};
  try {
    receive({hallEAccount:{signedIn:true,needsSignIn:false,scope:'test-recipient'},sharedProjectsEnabled:true});
    acceptInboxInvitation({token:'synthetic-inbox-code'});
    assert.deepEqual(sent.at(-1),['sharedProjectAcceptInvite',{token:'synthetic-inbox-code'}]);
    openSharedProject({id:'project-a',name:'Riela'});
    openSharedProject({id:'project-b',name:'Orilla'});
    nativeResult({sharedProject:{projectId:'project-a',role:'owner'}});
    assert.equal(data.sharedProject.projectId,'project-b');
    assert.equal(data.sharedProject.loading,true);
  } finally { delete globalThis.HallENative; }
});


test('opening a joined project dismisses the success notice but preserves approval and error notices', () => {
  data.sharedProjectsEnabled = true;
  globalThis.HallENative = { dispatch() {} };
  try {
    ui.message = 'Te uniste al proyecto.';
    openSharedProject({ id: 'joined', name: 'Proyecto' });
    assert.equal(ui.message, '');
    assert.equal(ui.page, 'sharedProject');
    for (const notice of ['Solicitud pendiente de aprobación.', 'No se pudo cargar el proyecto.']) {
      ui.message = notice;
      openSharedProject({ id: 'other', name: 'Otro proyecto' });
      assert.equal(ui.message, notice);
    }
  } finally {
    ui.message = '';
    delete globalThis.HallENative;
  }
});

test('team review sends only confirmed recipients and stops on an unknown result', async () => {
  const {toggleTeammate,inviteToSharedProject,inviteTargets,teamSuggestions,confirmInviteReview,cancelInviteReview} = await import('../src/model.mjs');
  const sent=[];
  globalThis.HallENative={dispatch:(action,body)=>sent.push([action,JSON.parse(body)])};
  try {
    data.sharedProjectsEnabled=true;
    openSharedProject({id:'sur',name:'Estudio Sur'});
    nativeResult({sharedProject:{projectId:'sur',role:'owner',memberships:[{memberEmail:'member@example.test'}],
      suggestions:['ana','beto','luz','member'].map(name=>({email:name+'@example.test'}))}});
    assert.equal(teamSuggestions().length,3);
    toggleTeammate('ana@example.test');
    toggleTeammate('beto@example.test');
    toggleTeammate('luz@example.test');
    toggleTeammate('luz@example.test');
    ui.sharedInviteEmail='ANA@example.test, extra@example.test';
    assert.deepEqual(inviteTargets(),['ana@example.test','beto@example.test','extra@example.test']);
    assert.equal(sent.length,1);
    // Tapping "Invitar" only opens the review: nothing is sent until its explicit confirmation.
    inviteToSharedProject();inviteToSharedProject();
    assert.equal(sent.length,1);
    assert.deepEqual(ui.inviteReview.emails,['ana@example.test','beto@example.test','extra@example.test']);
    assert.equal(ui.inviteReview.projectName,'Estudio Sur');
    assert.equal(ui.inviteReview.grant.role,'member');
    cancelInviteReview();
    assert.equal(ui.inviteReview,null);
    assert.equal(sent.length,1);
    confirmInviteReview();
    assert.equal(sent.length,1,'confirming without an open review sends nothing');
    inviteToSharedProject();
    confirmInviteReview();
    assert.equal(sent.length,2);
    const first=sent.at(-1)[1];
    assert.equal(first.confirmed,true);
    assert.equal(first.historicalScope,'from_join');
    assert.equal(first.role,'member');
    nativeResult({sharedInvitationCreated:{...first,requestId:'stale'}});
    assert.equal(sent.length,2);
    nativeResult({sharedInvitationCreated:first});
    assert.equal(sent.at(-1)[1].targetEmail,'beto@example.test');
    nativeResult({sharedInviteFailed:sent.at(-1)[1]});
    assert.equal(sent.length,3);
    assert.equal(ui.teamReceipts.length,1);
    assert.deepEqual(inviteTargets(),['extra@example.test']);
    assert.match(ui.teamWarning,/beto/);
    receive({hallEAccount:{scope:'new',signedIn:true,needsSignIn:false}});
    assert.equal(ui.teamReceipts.length,0);
    assert.equal(ui.sharedInviteEmail,'');
  } finally {delete globalThis.HallENative;}
});
