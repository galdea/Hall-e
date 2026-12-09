// States of the current (pre-redesign) UI, for the before/after comparison.
import { pushProjects } from './evidence-fixtures.mjs';
const pageHeight = p => p.eval('document.documentElement.scrollHeight');
export const scenarios = [
  { name: '01-home-idle-3-projects', run: async p => {} },
  { name: '02-home-0-projects', run: async p => { await p.eval(pushProjects(0)); } },
  { name: '03-home-5-projects-bay', run: async p => { await p.eval(pushProjects(5)); await p.eval('scrollTo(0,380)'); } },
  { name: '04-home-52-projects-bay', run: async p => { await p.eval(pushProjects(50)); await p.eval('scrollTo(0,380)'); return 'scrollHeight ' + await pageHeight(p); } },
  { name: '05-home-52-projects-bottom', run: async p => { await p.eval(pushProjects(50)); await p.eval('scrollTo(0,document.documentElement.scrollHeight)'); } },
  { name: '06-recording', run: async p => { await p.click('.hero-record'); await p.wait(1300); } },
  { name: '07-after-capture', run: async p => { await p.click('.hero-record'); await p.wait(1200); await p.click('.hero-record'); await p.wait(400); } },
  { name: '08-calendar', run: async p => { await p.clickText('Calendario'); } },
  { name: '09-detail', run: async p => { await p.clickText('Calendario'); await p.clickText('Revisión de producto'); } },
  { name: '10-projects', run: async p => { await p.clickText('Proyectos'); await p.wait(200); } },
  { name: '11-settings', run: async p => { await p.clickText('Ajustes'); } },
  { name: '12-small-320', width: 320, height: 640, run: async p => {} },
];
