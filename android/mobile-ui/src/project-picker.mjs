// Pure logic for the project picker sheet: search, recents and how duplicate names are told apart.
// The picker never reorders what native sends (rows arrive most-recently-used first) and never invents
// fields: `workspace` and `canCreate` are honoured only when the snapshot carries them.

/** Lower-case, accent-free text, so «nunoa» finds «Ñuñoa» and «clinica» finds «Clínica». */
export const fold = text => String(text ?? '').normalize('NFD').replace(/\p{M}/gu, '').toLowerCase().trim();

/**
 * Normalised options from either source.
 *  - account rows: [{id, name, workspace?}]
 *  - local projects (phone-only labels): ['Nombre', ...], where the name is also the value.
 */
export function toOptions(source) {
  const list = Array.isArray(source) ? source : [];
  const options = list.map(item => typeof item === 'string'
    ? { id: item, name: item, workspace: '' }
    : { id: String(item?.id ?? ''), name: String(item?.name ?? ''), workspace: String(item?.workspace ?? '') })
    .filter(option => option.id && option.name);
  // Same visible name twice: say which is which. With a workspace that is the workspace; without one, a
  // short reference from the id, so a screen reader never hears two identical buttons.
  const counts = new Map();
  for (const option of options) counts.set(fold(option.name), (counts.get(fold(option.name)) || 0) + 1);
  return options.map(option => {
    const duplicate = counts.get(fold(option.name)) > 1;
    const detail = option.workspace || (duplicate ? `Mismo nombre · ref. ${option.id.slice(-4).toUpperCase()}` : '');
    return { ...option, duplicate, detail, key: fold(`${option.name} ${option.workspace}`) };
  });
}

/** Options matching every word of the query; names that start with it first, native order otherwise. */
export function filterOptions(options, query) {
  const words = fold(query).split(/\s+/).filter(Boolean);
  if (!words.length) return options;
  const hits = options.filter(option => words.every(word => option.key.includes(word)));
  const first = fold(query);
  return [...hits.filter(o => fold(o.name).startsWith(first)), ...hits.filter(o => !fold(o.name).startsWith(first))];
}

/** Whether the query names a project that does not exist yet (case and accents ignored). */
export function canOfferCreate(options, query, allowed = true) {
  const name = String(query ?? '').trim();
  if (!allowed || !name) return false;
  return !options.some(option => fold(option.name) === fold(name));
}

/**
 * Sections for the sheet. Recents are only shown when the list is long enough to need them, and only for
 * ids actually used: the current selection and the picks made in this session.
 */
export function pickerSections(options, { query = '', selected = '', recent = [], recentLimit = 4, recentThreshold = 8 } = {}) {
  const matches = filterOptions(options, query);
  if (fold(query) || options.length < recentThreshold) return [{ id: 'all', title: '', items: matches }];
  const ids = [...new Set([selected, ...recent].filter(Boolean))];
  const recents = ids.map(id => options.find(o => o.id === id)).filter(Boolean).slice(0, recentLimit);
  if (!recents.length) return [{ id: 'all', title: 'Todos los proyectos', items: matches }];
  return [{ id: 'recent', title: 'Usados hace poco', items: recents }, { id: 'all', title: 'Todos los proyectos', items: matches }];
}

/** The text on the closed field. */
export function selectionLabel(options, selected, noneLabel = 'Sin proyecto') {
  if (!selected) return noneLabel;
  const option = options.find(o => o.id === selected);
  if (!option) return noneLabel;
  return option.workspace ? `${option.name} · ${option.workspace}` : option.name;
}

/** Remembers picks for "Usados hace poco"; most recent first, no duplicates. */
export function rememberPick(recent, id, limit = 6) {
  if (!id) return recent;
  return [id, ...recent.filter(other => other !== id)].slice(0, limit);
}
