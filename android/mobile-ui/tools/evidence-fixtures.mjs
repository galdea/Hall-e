// Synthetic projects only: invented Chilean-sounding clients, never real account data.
const BASE = ['Auditoría Banco Andes', 'Clínica Oriente', 'Minera Norte', 'Retail Sur', 'Viña Colchagua',
  'Municipalidad Ñuñoa', 'Constructora Pacífico', 'Seguros Austral', 'Transporte Maipo', 'Agrícola Biobío'];
export function projectRows(count) {
  const rows = [];
  for (let i = 0; i < count; i++) {
    const round = Math.floor(i / BASE.length);
    rows.push({ id: 'p' + i, name: BASE[i % BASE.length] + (round ? ' ' + (round + 1) : '') });
  }
  // Two same-named projects in different workspaces (the duplicate case the picker must tell apart).
  if (count >= 50) rows.push({ id: 'dup-a', name: 'Plan anual', workspace: 'Equipo Ventas' }, { id: 'dup-b', name: 'Plan anual', workspace: 'Equipo Finanzas' });
  return rows;
}
// Pushes projects through the same bridge native snapshots use.
export const pushProjects = (count, selected = '') =>
  `hallEReceive({recordProjects:{signedIn:true,canCreate:true,selected:${JSON.stringify(selected)},rows:${JSON.stringify(projectRows(count))}}})`;
