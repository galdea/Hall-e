// DOM-level checks of the packaged bundle in headless Chrome: the project picker flow, the record control
// and basic accessibility (names, focus, touch size). Synthetic data only. Skips where Chrome is absent.
// This is not TalkBack: it checks the accessibility tree and focus the WebView exposes to it.
import test from 'node:test';
import assert from 'node:assert/strict';
import { fileURLToPath } from 'node:url';
import { launch, serve, chromeAvailable } from '../tools/cdp.mjs';
import { pushProjects } from '../tools/evidence-fixtures.mjs';

const bundle = fileURLToPath(new URL('../../app/src/main/assets/orbita/', import.meta.url));
const skip = chromeAvailable() ? false : 'Chrome not installed';

// A native-like bridge: every dispatch is recorded, so payloads can be compared with the old UI's.
const NATIVE = `globalThis.sent=[];globalThis.HallENative={dispatch(a,p){sent.push([a,JSON.parse(p)])}};
hallEReceive({hallEAccount:{needsSignIn:false,scope:'s1',signedIn:true},meetings:[],projects:[],agenda:{state:'ok'}})`;

test('project picker, record control and accessibility', { skip, timeout: 120000 }, async t => {
  const server = await serve(bundle);
  const browser = await launch();
  const { page } = browser;
  // Grafito: the project is a chip on the capture screen, and the chip opens the same sheet.
  const trigger = '.chip-proj';
  const label = () => page.eval(`document.querySelector('${trigger} .field-value').textContent`);
  const sheetOpen = () => page.eval(`!!document.querySelector('.sheet')`);
  const focused = () => page.eval(`document.activeElement.getAttribute('aria-label')||document.activeElement.className`);
  try {
    await t.test('a visible project is two taps away: open, pick', async () => {
      await page.open(server.url);
      await page.eval(NATIVE); await page.eval(pushProjects(5));
      await page.click(trigger);
      assert.equal(await sheetOpen(), true);
      assert.equal(await focused(), 'Buscar proyecto', 'search is focused when the sheet opens');
      await page.clickText('Minera Norte', '.sheet .option');
      assert.equal(await sheetOpen(), false);
      assert.deepEqual(await page.eval('sent.at(-1)'), ['recordProject', { id: 'p2' }], 'same payload the chips sent');
      assert.match(await focused(), /Proyecto:/, 'focus returns to the field');
    });

    await t.test('50+ projects: type, Enter picks the first accent-insensitive match', async () => {
      await page.open(server.url);
      await page.eval(NATIVE); await page.eval(pushProjects(50));
      await page.click(trigger);
      await page.type('nunoa');
      const names = await page.eval(`[...document.querySelectorAll('.sheet .option:not(.option-create) .option-name')].map(n=>n.textContent)`);
      assert.ok(names.length >= 1 && names.every(n => n.startsWith('Municipalidad Ñuñoa')), names.join(','));
      await page.key('Enter');
      assert.equal(await sheetOpen(), false);
      assert.deepEqual(await page.eval('sent.at(-1)'), ['recordProject', { id: 'p5' }]);
    });

    await t.test('duplicate names are distinguishable to a screen reader', async () => {
      await page.open(server.url);
      await page.eval(NATIVE); await page.eval(pushProjects(50));
      await page.click(trigger);
      await page.type('plan anual');
      const texts = await page.eval(`[...document.querySelectorAll('.sheet .option')].map(b=>b.textContent.trim())`);
      assert.equal(texts.length, 2);
      assert.notEqual(texts[0], texts[1]);
    });

    await t.test('same-named projects without a workspace (what native sends) still differ', async () => {
      await page.open(server.url);
      await page.eval(NATIVE);
      await page.eval(`hallEReceive({recordProjects:{signedIn:true,canCreate:true,selected:'',rows:[{id:'bare-b',name:'Cierre de mes'},{id:'bare-a',name:'Cierre de mes'},{id:'x',name:'Otro cliente'}]}})`);
      await page.click(trigger);
      const texts = await page.eval(`[...document.querySelectorAll('.sheet .option')].map(b=>b.textContent.trim()).filter(t=>t.startsWith('Cierre de mes'))`);
      assert.equal(texts.length, 2);
      assert.notEqual(texts[0], texts[1]);
      assert.ok(texts.every(text => !/bare-/.test(text)));
    });

    await t.test('create inline sends only the create action, never a share or publish', async () => {
      await page.open(server.url);
      await page.eval(NATIVE); await page.eval(pushProjects(50));
      await page.click(trigger);
      await page.type('Licitación Puerto');
      await page.click('.sheet .option-create');
      assert.deepEqual(await page.eval('sent.filter(([a])=>a!=="refresh")'), [['newRecordProject', { name: 'Licitación Puerto' }]]);
    });

    await t.test('Escape and the Android back hook close the sheet', async () => {
      await page.open(server.url);
      await page.eval(NATIVE); await page.eval(pushProjects(5));
      await page.click(trigger);
      await page.key('Escape');
      assert.equal(await sheetOpen(), false);
      await page.click(trigger);
      assert.equal(await page.eval('imbaContextBack()'), true);
      await page.wait(100);
      assert.equal(await sheetOpen(), false);
      assert.equal(await page.eval('imbaContextBack()'), false, 'nothing open: back is native again');
    });

    await t.test('Android back leaves a tab for the capture screen before leaving the app', async () => {
      await page.open(server.url);
      await page.clickText('Ajustes', '.bottom-nav button');
      assert.equal(await page.eval(`!!document.querySelector('.capture')`), false);
      assert.equal(await page.eval('imbaContextBack()'), true, 'a tab steps back to the capture screen');
      await page.wait(100);
      assert.equal(await page.eval(`!!document.querySelector('.capture')`), true);
      assert.equal(await page.eval('imbaContextBack()'), false, 'on the capture screen back is native');
    });

    await t.test('0 projects: empty state, Sin proyecto and create remain', async () => {
      await page.open(server.url);
      await page.eval(NATIVE); await page.eval(pushProjects(0));
      await page.click(trigger);
      const text = await page.eval(`document.querySelector('.sheet').textContent`);
      assert.match(text, /Sin proyecto/);
      assert.match(text, /Todavía no hay proyectos/);
      await page.type('Primero');
      assert.match(await page.eval(`document.querySelector('.sheet').textContent`), /Crear proyecto «Primero»/);
    });

    await t.test('canCreate:false from native hides create (forward-compatible, not sent today)', async () => {
      await page.open(server.url);
      await page.eval(NATIVE);
      await page.eval(`hallEReceive({recordProjects:{signedIn:true,canCreate:false,selected:'',rows:[{id:'a',name:'Uno'}]}})`);
      await page.click(trigger);
      await page.type('Nuevo');
      assert.equal(await page.eval(`!!document.querySelector('.sheet .option-create')`), false);
    });

    // P0: the wordmark is decoration only. A stray tap on it must never start, stop or resume a recording;
    // the pill below is the one record/stop control and it names its action.
    await t.test('the wordmark is decorative; the pill records in one tap and Detener stops', async () => {
      await page.open(server.url);
      await page.eval(NATIVE);
      const idle = await page.eval(`(()=>{const m=document.querySelector('.wordmark-mark');return {button:!!document.querySelector('.hero button'),hidden:m.getAttribute('aria-hidden'),pill:document.querySelector('.action .pill').textContent.trim(),drawn:!!m.querySelector('.wm .wm-stroke')}})()`);
      assert.deepEqual(idle, { button: false, hidden: 'true', pill: 'Grabar', drawn: true });
      await page.click('.wordmark-mark');
      assert.deepEqual(await page.eval('sent.filter(([a])=>a!=="refresh").map(([a])=>a)'), [], 'tapping the mark sends nothing');
      await page.open(server.url);
      await page.click('.action .pill');
      await page.wait(1200);
      const live = await page.eval(`({timer:!!document.querySelector('[role=timer]'),stop:[...document.querySelectorAll('button')].some(b=>b.textContent.trim()==='Detener'),drawn:!!document.querySelector('.wm .wm-stroke'),status:document.querySelector('.statusline').textContent.trim()})`);
      assert.equal(live.timer, true);
      assert.equal(live.stop, true, 'an explicit Detener');
      assert.equal(live.drawn, true, 'the mark stays: it is the recording signal');
      assert.equal(live.status, 'Grabando en este teléfono');
      await page.click('.wordmark-mark');
      await page.wait(300);
      assert.equal(await page.eval(`document.querySelector('.statusline').textContent.trim()`), 'Grabando en este teléfono', 'a tap on the mark does not stop the recording');
      await page.clickText('Detener', '.action .pill');
      await page.wait(500);
      assert.equal(await page.eval(`document.querySelector('.statusline').textContent.trim()`), 'Grabación guardada');
    });

    await t.test('the mark moves only while recording, and never when motion is reduced', async () => {
      const marks = () => page.eval(`[...document.querySelectorAll('.wm .wm-stroke')].map(s=>s.getAttribute('stroke-dashoffset')).join(',')`);
      await page.open(server.url, { motion: true });
      const still = await marks();
      await page.wait(700);
      assert.equal(await marks(), still, 'idle is drawn and calm');
      await page.click('.action .pill');
      await page.wait(900);
      const drawing = await marks();
      await page.wait(700);
      assert.notEqual(await marks(), drawing, 'recording draws and undraws in a loop');
      await page.open(server.url); // prefers-reduced-motion: reduce
      await page.click('.action .pill');
      await page.wait(900);
      const reduced = await marks();
      await page.wait(700);
      assert.equal(await marks(), reduced, 'reduced motion holds the mark drawn');
    });

    await t.test('both embedded fonts load under the page CSP', async () => {
      await page.open(server.url);
      const fonts = await page.eval(`(async()=>{await document.fonts.ready;
        const plex=await document.fonts.load('400 16px "IBM Plex Sans"');
        const mono=await document.fonts.load('300 36px "Martian Mono"');
        return {plex:plex.length,mono:mono.length,timer:getComputedStyle(document.querySelector('.timer')).fontFamily,body:getComputedStyle(document.body).fontFamily}})()`);
      assert.ok(fonts.plex > 0, 'IBM Plex Sans did not load (CSP font-src?)');
      assert.ok(fonts.mono > 0, 'Martian Mono did not load (CSP font-src?)');
      assert.match(fonts.timer, /Martian Mono/, 'the clock is the only place the mono is used');
      assert.match(fonts.body, /IBM Plex Sans/);
    });

    await t.test('the name field and advanced on-device language control open their sheets', async () => {
      await page.open(server.url);
      await page.click('.chip-name');
      assert.equal(await page.eval("document.querySelectorAll('.sheet button').length"), 1);
      await page.click('.sheet button');
      assert.equal(await sheetOpen(), false);
      await page.click('.chip-name');
      assert.equal(await sheetOpen(), true);
      assert.equal(await page.eval('document.activeElement.tagName'), 'INPUT', 'the name field is focused');
      await page.key('Escape');
      assert.equal(await sheetOpen(), false);
      assert.equal(await page.eval("!!document.querySelector('.chip-lang')"), false);
      await page.eval(NATIVE);
      await page.eval(`hallEReceive({phoneTranscription:true})`);
      await page.clickText('Ajustes', 'nav button');
      await page.clickText('Avanzado: idioma en este teléfono', 'summary');
      await page.click('.chip-lang');
      assert.equal(await sheetOpen(), true);
      await page.clickText('Inglés', '.sheet .option');
      assert.equal(await sheetOpen(), false);
      assert.equal(await page.eval(`document.querySelector('.chip-lang .field-value').textContent`), 'Inglés');
    });

    await t.test('Enter on an empty search hides nothing and picks nothing', async () => {
      await page.open(server.url);
      await page.eval(NATIVE); await page.eval(pushProjects(5));
      await page.click(trigger);
      await page.key('Enter');
      assert.equal(await sheetOpen(), true);
      assert.deepEqual(await page.eval('sent.filter(([a])=>a==="recordProject")'), []);
    });

    await t.test('microphone denied: Grabar comes back enabled and the reason stays visible', async () => {
      await page.open(server.url);
      await page.eval(NATIVE);
      await page.click('.action .pill');
      assert.deepEqual(await page.eval('sent.at(-1)[0]'), 'quickRecord');
      // What MainActivity sends when RECORD_AUDIO is refused (onRequestPermissionsResult → showError).
      await page.eval(`hallEResult({error:'No se concedió acceso al micrófono. La reunión quedó guardada sin grabar.'})`);
      await page.wait(150);
      const state = await page.eval(`({mark:[...document.querySelectorAll('.action .pill')].some(b=>b.textContent.trim()==='Grabar'&&!b.disabled),toast:document.querySelector('.toast')?.textContent||'',stop:[...document.querySelectorAll('button')].some(b=>b.textContent.trim()==='Detener')})`);
      assert.equal(state.mark, true, 'one tap retries');
      assert.match(state.toast, /micrófono/);
      assert.equal(state.stop, false, 'no recording is implied');
    });

    await t.test('share sheet sends the same native actions as the old buttons', async () => {
      await page.open(server.url);
      await page.eval(NATIVE);
      await page.eval(`hallEReceive({preview:false,hallEAccount:{signedIn:true,needsSignIn:false,scope:'u',shareLinks:true},meetings:[{id:'m1',title:'Reunión sintética',date:${JSON.stringify(new Date().toISOString().slice(0, 10))},time:'10:00',status:'RECORDED',hasTranscript:true,hasAccountTranscript:true,actions:['PLAY','SHARE_AUDIO','DELETE']}],today:${JSON.stringify(new Date().toISOString().slice(0, 10))}})`);
      await page.click('.meeting-actions .icon-button');
      const rows = await page.eval(`[...document.querySelectorAll('.sheet .option-name')].map(el=>el.textContent.trim())`);
      assert.deepEqual(rows, ['Compartir .md', 'Copiar transcripción', 'Guardar .md', 'Compartir enlace', 'Compartir audio']);
      await page.click('.sheet .icon-button[aria-label="Cerrar"]');
      for (const [row, action] of [['Compartir .md', 'shareMarkdown'], ['Copiar transcripción', 'copyTranscript'], ['Guardar .md', 'saveMarkdown'], ['Compartir enlace', 'shareLink'], ['Compartir audio', 'shareAudio']]) {
        await page.click('.meeting-actions .icon-button');
        assert.equal(await page.eval(`document.querySelector('.sheet button.option:not([disabled])')===document.activeElement`), true, 'focus starts on the first action');
        await page.clickText(row, '.sheet .option');
        assert.deepEqual(await page.eval('sent.at(-1)'), [action, { id: 'm1' }]);
        assert.equal(await sheetOpen(), false);
      }
    });

    await t.test('the recording pill is a way back, not a live region that reads the clock aloud', async () => {
      await page.open(server.url);
      await page.click('.action .pill');
      await page.wait(1100);
      await page.clickText('Ajustes', '.bottom-nav button');
      const pill = await page.eval(`(()=>{const p=document.querySelector('.live-pill');return {role:p.getAttribute('role'),live:p.closest('[aria-live],[role=status],[role=timer]')!==null,label:p.getAttribute('aria-label')}})()`);
      assert.equal(pill.live, false);
      assert.match(pill.label, /Ir a la grabación/);
      await page.click('.live-pill');
      assert.equal(await page.eval(`[...document.querySelectorAll('button')].some(b=>b.textContent.trim()==='Detener')`), true);
    });

    await t.test('every visible button has a name and a 44px touch target', async () => {
      const problems = [];
      for (const [setup, where] of [['', 'home'], ["document.querySelector('.chip-proj').click()", 'picker'], ["[...document.querySelectorAll('.bottom-nav button')].find(b=>b.textContent.includes('Ajustes')).click()", 'settings'], ["[...document.querySelectorAll('.bottom-nav button')].find(b=>b.textContent.includes('Calendario')).click()", 'calendar']]) {
        await page.open(server.url);
        await page.eval(pushProjects(5));
        if (setup) { await page.eval(setup); await page.wait(200); }
        const found = await page.eval(`[...document.querySelectorAll('button')].filter(b=>b.offsetParent!==null).map(b=>{const r=b.getBoundingClientRect();return {name:(b.getAttribute('aria-label')||b.textContent).trim(),w:Math.round(r.width),h:Math.round(r.height)}}).filter(b=>!b.name||b.w<44||b.h<44)`);
        for (const f of found) problems.push(`${where}: ${JSON.stringify(f)}`);
      }
      assert.deepEqual(problems, []);
    });

    await t.test('Grafito follows the system scheme, and five tab labels stay >= 11px and whole at 360/390px', async () => {
      const bg = () => page.eval(`getComputedStyle(document.documentElement).getPropertyValue('--bg').trim()`);
      await page.open(server.url, { scheme: 'dark' });
      assert.equal(await bg(), '#33353a');
      await page.open(server.url, { scheme: 'light' });
      assert.equal(await bg(), '#e4e3df');
      for (const width of [360, 390]) {
        await page.open(server.url, { width });
        await page.eval(NATIVE + ';hallEReceive({preview:false})');
        await page.wait(150);
        const nav = await page.eval(`[...document.querySelectorAll('.bottom-nav button')].map(b=>{const s=b.querySelector('span:last-child');const r=s.getBoundingClientRect();const lines=Math.round(r.height/parseFloat(getComputedStyle(s).lineHeight));return {t:s.textContent.trim(),px:parseFloat(getComputedStyle(s).fontSize),lines,fits:s.scrollWidth<=b.clientWidth}})`);
        assert.equal(nav.length, 5, `${width}px: five tabs`);
        for (const n of nav) {
          assert.ok(n.px >= 11, `${width}px ${n.t}: ${n.px}px`);
          assert.ok(n.fits && n.lines === 1, `${width}px ${n.t}: wraps or overflows ${JSON.stringify(n)}`);
        }
      }
    });

    await t.test('large text (130%) keeps the sheet inside the viewport', async () => {
      await page.open(server.url, { fontScale: 1.3, height: 640 });
      await page.eval(pushProjects(50));
      await page.click(trigger);
      const box = await page.eval(`(()=>{const r=document.querySelector('.sheet').getBoundingClientRect();return {top:r.top,bottom:r.bottom,h:innerHeight}})()`);
      assert.ok(box.top >= 0 && box.bottom <= box.h + 1, JSON.stringify(box));
    });
  } finally {
    await browser.close();
    await server.close();
  }
});

test('mobile team picker keeps access controls optional and confirms the visible selection', {skip,timeout:60000}, async () => {
  const server=await serve(bundle);
  const browser=await launch();
  const {page}=browser;
  try {
    await page.open(server.url,{width:320,height:844,fontScale:1.25});
    await page.eval(NATIVE+';hallEReceive({sharedProjectsEnabled:true})');
    await page.wait(150);
    await page.clickText('Proyectos','.bottom-nav button');
    await page.eval("hallEResult({accountProjects:{state:'ready',view:sent.find(x=>x[0]==='accountProjectList')[1].view,supported:true,rows:[{id:'sur',name:'Estudio Sur'}]}})");
    await page.wait(150);
    await page.click('.project-shared-btn');
    await page.eval("hallEResult({sharedProject:{projectId:'sur',role:'owner',memberships:[],suggestions:[{email:'ana@example.test',meetings:3},{email:'beto@example.test',meetings:1}]}})");
    await page.wait(150);
    assert.equal(await page.eval("document.querySelector('.team-options-more').open"),false);
    assert.equal(await page.eval("document.querySelector('.team-invite .primary').disabled"),true);
    await page.click('.team-option input');
    assert.equal(await page.eval("document.documentElement.scrollWidth"),320);
    assert.equal(await page.eval("document.querySelector('.team-invite .primary').textContent"),'Invitar a 1 persona');
    assert.equal(await page.eval("sent.filter(x=>x[0]==='sharedProjectInvite').length"),0);
    await page.click('.team-invite .primary');
    // A final review lists recipient, project, role and scope; cancelling sends nothing.
    assert.equal(await page.eval("sent.filter(x=>x[0]==='sharedProjectInvite').length"),0);
    const review=await page.eval("document.querySelector('.invite-review').textContent");
    for (const part of ['ana@example.test','Estudio Sur','Miembro','Desde que se unan']) assert.ok(review.includes(part),part);
    await page.clickText('Cancelar','.invite-review button');
    await page.wait(100);
    assert.equal(await page.eval("document.querySelector('.invite-review')"),null);
    assert.equal(await page.eval("sent.filter(x=>x[0]==='sharedProjectInvite').length"),0);
    await page.click('.team-invite .primary');
    await page.clickText('Enviar invitación','.invite-review button');
    assert.equal(await page.eval("sent.at(-1)[1].targetEmail"),'ana@example.test');
    assert.equal(await page.eval("sent.at(-1)[1].confirmed"),true);
    await page.eval("hallEResult({sharedInvitationCreated:{...sent.at(-1)[1],invitationId:'one',token:'demo'}})");
    await page.wait(150);
    assert.equal(await page.eval("document.querySelectorAll('.team-invite .callout details').length"),1);
  } finally {await browser.close();await server.close();}
});
