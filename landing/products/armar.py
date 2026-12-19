#!/usr/bin/env python3
"""Arma landing/products/dist, la carpeta que se publica en Cloudflare Pages (proyecto imba-products).
   /          portada (src/index.html)     /planit   /console   (src/)
   /context/  sitio de Imba Context (context/)
Uso, desde la raíz del repositorio: python3 landing/products/armar.py"""
import pathlib, shutil
AQUI = pathlib.Path(__file__).resolve().parent
D = AQUI / 'dist'
shutil.rmtree(D, ignore_errors=True)
shutil.copytree(AQUI / 'src', D, ignore=shutil.ignore_patterns('.*'))
shutil.copytree(AQUI / 'context', D / 'context', ignore=shutil.ignore_patterns('.*'))
shutil.copytree(AQUI / 'fonts', D / 'shared' / 'fonts', ignore=shutil.ignore_patterns('.*'))
for f in list(D.glob('*.html')) + [D / 'base.css']:
    t = f.read_text()
    f.write_text(t.replace('../context/', './context/').replace('../shared/', './shared/').replace('Vista previa local', 'Vista previa'))
# Las cabeceras del sitio, más noindex mientras sea una vista previa.
(D / '_headers').write_text((AQUI / '_headers').read_text().rstrip() + '\n  X-Robots-Tag: noindex\n')
archivos = [p for p in D.rglob('*') if p.is_file()]
print(f'dist listo: {len(archivos)} archivos, {sum(p.stat().st_size for p in archivos) / 1e6:.1f} MB')
