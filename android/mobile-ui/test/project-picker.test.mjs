import test from 'node:test';
import assert from 'node:assert/strict';
import { fold, toOptions, filterOptions, canOfferCreate, pickerSections, selectionLabel, rememberPick } from '../src/project-picker.mjs';
import { projectRows } from '../tools/evidence-fixtures.mjs';

test('search ignores accents, ñ and case', () => {
  const options = toOptions([{ id: '1', name: 'Municipalidad Ñuñoa' }, { id: '2', name: 'Clínica Oriente' }, { id: '3', name: 'Retail Sur' }]);
  assert.equal(fold('ÑUÑOA'), 'nunoa');
  assert.deepEqual(filterOptions(options, 'nunoa').map(o => o.id), ['1']);
  assert.deepEqual(filterOptions(options, 'CLINICA').map(o => o.id), ['2']);
  assert.deepEqual(filterOptions(options, 'sur retail').map(o => o.id), ['3'], 'every word, any order');
  assert.deepEqual(filterOptions(options, 'zz').map(o => o.id), []);
});

test('native order is kept; prefix matches come first only while searching', () => {
  const options = toOptions([{ id: 'a', name: 'Plan Minera' }, { id: 'b', name: 'Minera Norte' }]);
  assert.deepEqual(filterOptions(options, '').map(o => o.id), ['a', 'b']);
  assert.deepEqual(filterOptions(options, 'min').map(o => o.id), ['b', 'a']);
});

test('duplicate names are told apart by workspace, or by position when native sends none', () => {
  const withWorkspace = toOptions([{ id: 'x1', name: 'Plan anual', workspace: 'Ventas' }, { id: 'x2', name: 'Plan anual', workspace: 'Finanzas' }]);
  assert.deepEqual(withWorkspace.map(o => o.detail), ['Ventas', 'Finanzas']);
  assert.equal(selectionLabel(withWorkspace, 'x2'), 'Plan anual · Finanzas');
  // Native sends only {id, name} today. The rows must still differ, without leaking a slice of the id.
  const bare = toOptions([{ id: 'uuid-aaaa-1111', name: 'Plan anual' }, { id: 'uuid-bbbb-2222', name: 'plan ANUAL' }, { id: 'u3', name: 'Otro' }]);
  assert.deepEqual(bare.map(o => o.detail), ['Mismo nombre · 1 de 2', 'Mismo nombre · 2 de 2', '']);
  assert.equal(selectionLabel(bare, 'uuid-bbbb-2222'), 'plan ANUAL');
  // Native reorders rows by recent use; the ordinal stays with the project.
  const reordered = toOptions([{ id: 'uuid-bbbb-2222', name: 'plan ANUAL' }, { id: 'uuid-aaaa-1111', name: 'Plan anual' }]);
  assert.deepEqual(reordered.map(o => o.detail), ['Mismo nombre · 2 de 2', 'Mismo nombre · 1 de 2']);
  assert.equal(bare[0].duplicate, true);
  assert.equal(bare[2].duplicate, false);
});

test('create is offered for a new name only, and only when allowed', () => {
  const options = toOptions(['Retail Sur']);
  assert.equal(canOfferCreate(options, 'retail sur'), false, 'existing name, accents and case ignored');
  assert.equal(canOfferCreate(options, 'Retail Norte'), true);
  assert.equal(canOfferCreate(options, '   '), false);
  assert.equal(canOfferCreate(options, 'Nuevo', false), false);
});

test('local projects (plain names) are options whose value is the name', () => {
  assert.deepEqual(toOptions(['A', 'B']).map(o => [o.id, o.name]), [['A', 'A'], ['B', 'B']]);
  assert.deepEqual(toOptions(null), []);
  assert.deepEqual(toOptions([{ id: '', name: 'sin id' }, { id: '1', name: '' }]), [], 'incomplete rows are dropped, not shown blank');
});

test('0, 5 and 50+ projects produce the expected sections', () => {
  assert.deepEqual(pickerSections(toOptions([]), {}), [{ id: 'all', title: '', items: [] }]);
  const five = toOptions(projectRows(5));
  const s5 = pickerSections(five, { selected: 'p2' });
  assert.equal(s5.length, 1, 'short lists never need a recents section');
  assert.equal(s5[0].items.length, 5);
  const many = toOptions(projectRows(50));
  assert.equal(many.length, 52);
  const s50 = pickerSections(many, { selected: 'p7', recent: ['p3', 'p7', 'missing'] });
  assert.deepEqual(s50.map(s => s.id), ['recent', 'all']);
  assert.deepEqual(s50[0].items.map(o => o.id), ['p7', 'p3'], 'selected first, unknown ids dropped');
  assert.equal(s50[1].items.length, 52, 'recents are a shortcut, not removed from the full list');
  const searching = pickerSections(many, { query: 'biobio', selected: 'p7' });
  assert.equal(searching.length, 1);
  assert.ok(searching[0].items.every(o => o.name.startsWith('Agrícola Biobío')));
  assert.deepEqual(pickerSections(many, {}).map(s => s.id), ['all'], 'no recents yet: one list');
});

test('remembered picks stay unique and bounded', () => {
  let recent = [];
  for (const id of ['a', 'b', 'a', 'c', 'd', 'e', 'f', 'g']) recent = rememberPick(recent, id);
  assert.deepEqual(recent, ['g', 'f', 'e', 'd', 'c', 'a']);
  assert.deepEqual(rememberPick(recent, ''), recent);
});
