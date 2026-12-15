import assert from 'node:assert/strict';
import { copyFileSync, mkdtempSync, rmSync } from 'node:fs';
import { join } from 'node:path';
import { tmpdir } from 'node:os';
import { test } from 'node:test';
import accountWorker from '../src/account-worker.mjs';
import { openAccountDatabase } from '../test-support/account.mjs';

test('a synthetic account database recovers from a local SQLite backup after database loss', async t => {
  const directory=mkdtempSync(join(tmpdir(),'imba-synthetic-recovery-'));
  const databasePath=join(directory,'account.sqlite'), backupPath=join(directory,'backup.sqlite');
  let db=openAccountDatabase(databasePath);
  const codes=new Map(), env={ACCOUNT_DB:db,ACCOUNT_AUTH_SECRET:'synthetic recovery fixture secret',ACCOUNT_RELAXED_LIMITS:'yes',
    ACCOUNT_MAILER:{async fetch(_url,options) {
      const {email,code}=JSON.parse(options.body); codes.set(email,code); return new Response(null,{status:204});
    }}};
  const origin='https://recovery.example.test/account/v1';
  async function call(path,method='GET',body,token) {
    const headers=new Headers(); if(token)headers.set('Authorization',`Bearer ${token}`);
    if(body!==undefined)headers.set('Content-Type','application/json');
    return accountWorker.fetch(new Request(origin+path,{method,headers,body:body===undefined?undefined:JSON.stringify(body)}),env);
  }
  t.after(()=>{try{db.close()}catch{};rmSync(directory,{recursive:true,force:true});});

  const email='synthetic-recovery@example.test';
  const started=await call('/auth/email/start','POST',{email}); assert.equal(started.status,200);
  const {challengeId}=await started.json();
  const signedIn=await call('/auth/email/verify','POST',{challengeId,code:codes.get(email)}); assert.equal(signedIn.status,200);
  const session=await signedIn.json();
  const initial=await call('/auth/session','GET',undefined,session.token); assert.equal(initial.status,200);
  assert.equal((await initial.json()).userId,session.userId);

  db.close();
  copyFileSync(databasePath,backupPath);
  rmSync(databasePath);
  copyFileSync(backupPath,databasePath);
  db=openAccountDatabase(databasePath,{migrate:false}); env.ACCOUNT_DB=db;

  const recovered=await call('/auth/session','GET',undefined,session.token); assert.equal(recovered.status,200);
  const restored=await recovered.json();
  assert.equal(restored.userId,session.userId);
  assert.equal((await db.prepare('SELECT email FROM account_emails WHERE user_id=?').bind(session.userId).first('email')),email);
});
