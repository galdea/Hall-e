import test from 'node:test';
import assert from 'node:assert/strict';
import {data,ui,navigate,nativeResult,manageAccountProject} from '../src/model.mjs';

// These native journeys start after the Imba-Context owner has signed in.
test.beforeEach(() => { data.hallEAccount = {signedIn:true, needsSignIn:false, scope:'test-owner'}; });

test('Projects tab scopes rows, deep links and late native responses to the displayed account',()=>{
  const sent=[];
  globalThis.HallENative={dispatch:(action,body)=>sent.push([action,JSON.parse(body)])};
  try {
    data.projects=['Local only'];
    ui.page='home'; navigate('projects');
    const [action,{view}]=sent.shift(); assert.equal(action,'accountProjectList');
    const first={view,state:'ready',handle:'first',rows:[{id:'duplicate-id',name:'Only in A'}]};
    nativeResult({accountProjects:first});
    manageAccountProject(first,'edit',first.rows[0]);
    assert.deepEqual(sent.shift(),['manageAccountProject',{view,handle:'first',mode:'edit',id:'duplicate-id'}]);
    const second={view,state:'ready',handle:'second',rows:[{id:'duplicate-id',name:'Only in B'}]};
    nativeResult({accountProjects:second});
    manageAccountProject(first,'edit',first.rows[0]);
    manageAccountProject(second,'edit',first.rows[0]);
    assert.equal(sent.length,0);
    manageAccountProject(second,'new');
    assert.deepEqual(sent.shift(),['manageAccountProject',{view,handle:'second',mode:'new'}]);
    assert.deepEqual(data.projects,['Local only']);
    navigate('calendar');assert.equal(data.accountProjects,null);
    assert.equal(sent.shift()[0],'leaveAccountProjects');
    navigate('projects');const next=sent.shift()[1].view;
    nativeResult({accountProjects:first});assert.equal(data.accountProjects.state,'loading');
    nativeResult({accountProjects:{state:'signedOut',view:next}});assert.equal(data.accountProjects.state,'signedOut');
  } finally { delete globalThis.HallENative;ui.page='home'; }
});
