// Usage: ACCOUNT_WORKER_TOOLS=/absolute/path/to/node_modules node scripts/account-invitation-workerd-smoke.mjs
// Disposable local workerd/D1 only. All external egress is intercepted.
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { startAccountRuntime } from '../test-support/local-runtime.mjs';

const codes = new Map();
const origin = 'https://fixture.test';
const { runtime, db } = await startAccountRuntime({
  r2Buckets: [],
  bindings: {
    ACCOUNT_AUTH_SECRET: 'synthetic-workerd-invitation-secret-never-deployed',
    ACCOUNT_RESEND_KEY: 'synthetic-mail-key', ACCOUNT_MAIL_FROM: 'QA <qa@example.test>',
    ACCOUNT_PUBLIC_ORIGIN: origin, ACCOUNT_RELAXED_LIMITS: 'yes', ACCOUNT_SHARED_PROJECTS: 'on',
  },
  async outboundService(request) {
    assert.equal(request.url, 'https://api.resend.com/emails');
    const message = await request.json();
    assert.ok(message.to[0].endsWith('@example.test'));
    codes.set(message.to[0], message.text.match(/\b\d{8}\b/)[0]);
    return Response.json({ id: randomUUID() });
  },
});
try {
  async function call(method, route, token, payload, status = 200) {
    const headers = {};
    if (token) headers.authorization = `Bearer ${token}`;
    if (payload !== undefined) headers['content-type'] = 'application/json';
    const res = await runtime.dispatchFetch(origin + '/account/v1' + route, {
      method, headers, body: payload === undefined ? undefined : JSON.stringify(payload),
    });
    const body = await res.json();
    assert.ok((Array.isArray(status) ? status : [status]).includes(res.status), `${method} ${route}: ${JSON.stringify(body)}`);
    return body;
  }
  async function login(email) {
    const { challengeId } = await call('POST', '/auth/email/start', null, { email });
    return call('POST', '/auth/email/verify', null, { challengeId, code: codes.get(email) });
  }
  const owner = await login('owner@example.test');
  assert.equal((await call('GET', '/auth/session', owner.token)).features.idempotentInvitations, true);
  const member = await login('member@example.test');
  const projectId = randomUUID();
  const project = `/context/projects/${projectId}`;
  await call('PUT', `/projects/${projectId}`, owner.token, { baseRevision: 0, name: 'Synthetic workerd project' });
  const retryInvite = (extra = {}) => call('POST', project + '/invitations', owner.token, {
    targetEmail: 'retry@example.test', role: 'member', ...extra,
  }, 201);
  const parallel = await Promise.all(Array.from({ length: 6 }, () => retryInvite()));
  assert.equal(new Set(parallel.map(i => i.invitationId)).size, 1);
  assert.equal(new Set(parallel.map(i => i.token)).size, 1);
  assert.equal((await retryInvite()).token, parallel[0].token);
  assert.equal(await db.prepare("SELECT COUNT(*) AS n FROM imba_project_invitations WHERE project_id=? AND target_email='retry@example.test'")
    .bind(projectId).first('n'), 1);
  const different = await retryInvite({ requiresApproval: true });
  assert.notEqual(different.invitationId, parallel[0].invitationId);
  await db.prepare('UPDATE imba_project_invitations SET revoked_at=? WHERE id=?').bind(Date.now(), parallel[0].invitationId).run();
  const replacement = await retryInvite();
  assert.notEqual(replacement.invitationId, parallel[0].invitationId);
  await db.prepare('UPDATE imba_project_invitations SET expires_at=? WHERE id=?').bind(Date.now() - 1, replacement.invitationId).run();
  assert.notEqual((await retryInvite()).invitationId, replacement.invitationId);
  const invite = (role, requiresApproval) => call('POST', project + '/invitations', owner.token, {
    targetEmail: 'member@example.test', role, requiresApproval,
  }, 201);
  const accept = (token, expected = 200) => call('POST', '/context/invitations/accept', member.token, { token }, expected);
  const pending = await invite('guest', true);
  const inbox = token => call('GET', '/context/project-inbox', token);
  assert.deepEqual((await inbox(owner.token)).invitations, []);
  const received = (await inbox(member.token)).invitations.find(row => row.id === pending.invitationId);
  assert.equal(received.name, 'Synthetic workerd project');
  assert.equal(received.role, 'guest');
  assert.equal(received.requiresApproval, true);
  assert.equal(received.token, pending.token);
  assert.equal((await accept(received.token)).status, 'pending_approval');
  const competing = await invite('admin', false);
  const waiting = await inbox(member.token);
  assert.deepEqual(waiting.invitations, []);
  assert.equal(waiting.projects[0].status, 'pending_approval');
  assert.equal((await accept(competing.token, 409)).error, 'already_member');
  let membership = await db.prepare('SELECT role,status,revision FROM imba_project_memberships WHERE user_id=? AND project_id=? AND member_user_id=?')
    .bind(owner.userId, projectId, member.userId).first();
  assert.equal(membership.role, 'guest'); assert.equal(membership.status, 'pending_approval');
  const approvalPath = `${project}/memberships/${member.userId}/approve`;
  assert.equal((await call('POST', approvalPath, owner.token, {})).status, 'active');
  assert.equal((await inbox(member.token)).projects[0].status, 'active');
  const revision = (await db.prepare('SELECT revision FROM imba_project_memberships WHERE user_id=? AND project_id=? AND member_user_id=?')
    .bind(owner.userId, projectId, member.userId).first()).revision;
  assert.equal((await call('POST', approvalPath, owner.token, {})).status, 'active');
  assert.equal((await inbox(member.token)).projects[0].status, 'active');
  assert.equal((await db.prepare('SELECT revision FROM imba_project_memberships WHERE user_id=? AND project_id=? AND member_user_id=?')
    .bind(owner.userId, projectId, member.userId).first()).revision, revision);
  assert.equal((await accept(pending.token, 409)).error, 'invitation_already_consumed');
  await call('POST', `${project}/memberships/${member.userId}/revoke`, owner.token, {});
  const tomb = await db.prepare("SELECT revision, deleted_at FROM imba_sync_tombstones WHERE user_id=? AND scope_id=? AND entity_type='membership' AND entity_id=?")
    .bind(owner.userId, projectId, member.userId).first();
  assert.ok(tomb);
  assert.deepEqual(await inbox(member.token), { invitations: [], projects: [] });
  assert.equal((await accept(competing.token, 400)).error, 'membership_revoked');
  while (Date.now() <= Date.parse(tomb.deleted_at)) await new Promise(resolve => setTimeout(resolve, 2));
  const fresh = await invite('member', false);
  assert.equal((await accept(fresh.token)).status, 'active');
  membership = await db.prepare('SELECT role,status,revision FROM imba_project_memberships WHERE user_id=? AND project_id=? AND member_user_id=?')
    .bind(owner.userId, projectId, member.userId).first();
  assert.equal(membership.role, 'member'); assert.equal(membership.status, 'active');
  assert.ok(membership.revision > tomb.revision);
  assert.equal(await db.prepare("SELECT revision FROM imba_sync_tombstones WHERE user_id=? AND scope_id=? AND entity_type='membership' AND entity_id=?")
    .bind(owner.userId, projectId, member.userId).first(), null);
  assert.equal((await accept(fresh.token, 409)).error, 'invitation_already_consumed');
  const concurrentMember = await login('concurrent@example.test');
  const inviteConcurrent = role => call('POST', project + '/invitations', owner.token, {
    targetEmail: 'concurrent@example.test', role,
  }, [201, 409]);
  // Two different grants can race. The earlier response may already have lost its
  // authorization before it returns. Only the surviving grant may be accepted.
  const offers = await Promise.all([inviteConcurrent('guest'), inviteConcurrent('member')]);
  const live = (await inbox(concurrentMember.token)).invitations;
  assert.equal(live.length, 1);
  const winner = offers.find(i => i.invitationId === live[0].id);
  assert.ok(winner?.token);
  const superseded = offers.find(i => i !== winner);
  if (!superseded.token) assert.equal(superseded.error, 'invitation_no_longer_active');
  const competingResults = await Promise.all(offers.filter(i => i.token).map(i =>
    call('POST', '/context/invitations/accept', concurrentMember.token, { token: i.token }, [200, 403])));
  assert.equal(competingResults.filter(r => r.ok).length, 1);
  assert.equal(competingResults.find(r => r.ok).role, winner.role);
  if (superseded.token) assert.equal(competingResults.find(r => !r.ok).error, 'invitation_revoked');
  const concurrentRow = await db.prepare('SELECT role,status FROM imba_project_memberships WHERE user_id=? AND project_id=? AND member_user_id=?')
    .bind(owner.userId, projectId, concurrentMember.userId).first();
  assert.equal(concurrentRow.role, competingResults.find(r => r.ok).role);
  assert.equal(concurrentRow.status, 'active');
  const limited = await login('limited@example.test');
  const full = await login('full@example.test');
  const pendingMember = await login('pending@example.test');
  async function createAndAccept(user, email, role, historicalScope, requiresApproval = false) {
    const grant = await call('POST', project + '/invitations', owner.token, { targetEmail: email, role, historicalScope, requiresApproval }, 201);
    return call('POST', '/context/invitations/accept', user.token, { token: grant.token });
  }
  await createAndAccept(limited, 'limited@example.test', 'admin', 'from_join');
  await createAndAccept(full, 'full@example.test', 'admin', 'full_project');
  assert.equal((await createAndAccept(pendingMember, 'pending@example.test', 'member', 'full_project', true)).status, 'pending_approval');
  const pendingPath = `${project}/memberships/${pendingMember.userId}/approve`;
  assert.equal((await call('POST', pendingPath, limited.token, {}, 403)).error, 'insufficient_scope');
  assert.ok(await db.prepare('SELECT grant_id FROM imba_project_memberships WHERE user_id=? AND project_id=? AND member_user_id=?')
    .bind(owner.userId, projectId, pendingMember.userId).first('grant_id'));
  // Existing pre-migration pending grants have no id; full-scope approval still works.
  await db.prepare('UPDATE imba_project_memberships SET grant_id=NULL WHERE user_id=? AND project_id=? AND member_user_id=?')
    .bind(owner.userId, projectId, pendingMember.userId).run();
  assert.equal((await call('POST', pendingPath, full.token, {})).status, 'active');
  const recipient = await login('authority-target@example.test');
  const delegated = await call('POST', project + '/invitations', full.token, {
    ownerUserId: owner.userId, targetEmail: 'authority-target@example.test', ttlMs: 99 * 86400000,
  }, 201);
  const pendingAddresses = async () => (await call('GET',project+'/memberships',owner.token)).pendingInvitationEmails;
  assert.ok((await pendingAddresses()).includes('authority-target@example.test'));
  const issuedRow = await db.prepare('SELECT created_at,expires_at FROM imba_project_invitations WHERE id=?').bind(delegated.invitationId).first();
  assert.equal(issuedRow.expires_at - issuedRow.created_at, 7 * 86400000);
  assert.equal((await inbox(recipient.token)).invitations[0].id, delegated.invitationId);
  await db.prepare("UPDATE imba_project_memberships SET historical_scope='from_join',revision=revision+1 WHERE user_id=? AND project_id=? AND member_user_id=?")
    .bind(owner.userId, projectId, full.userId).run();
  assert.deepEqual((await inbox(recipient.token)).invitations, []);
  assert.ok(!(await pendingAddresses()).includes('authority-target@example.test'));
  const denied = await call('POST', '/context/invitations/accept', recipient.token, { token: delegated.token }, 403);
  assert.equal(denied.error, 'invitation_revoked');
  assert.equal(await db.prepare('SELECT consumed_at FROM imba_project_invitations WHERE id=?').bind(delegated.invitationId).first('consumed_at'), null);
  console.log('PASS local workerd/D1: pending protection, competing invitations, scoped approvals, approval replay, revocation and fresh re-invitation.');
} finally {
  await runtime.dispose();
}
