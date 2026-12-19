# Imba · sitio de productos

Sitio estático de https://imba-products.pages.dev/: una portada que lleva a Imba Context, Imba Planit e Imba Console.

- `src/`: portada (`index.html`), `planit.html`, `console.html`, estilos y guiones. `base.css` es una copia de la hoja de estilos del sitio de Imba Context; lo propio de cada producto va en `r8.css`.
- `context/`: el sitio de Imba Context que se publica en `/context/`.
- `fonts/`, `_headers`: tipografías y cabeceras (CSP estricta, sin estilos ni guiones en línea).

Armar y ver en local, desde la raíz del repositorio:

    python3 landing/products/armar.py
    python3 -m http.server 18480 --bind 127.0.0.1 --directory landing/products/dist

Publicar (Cloudflare Pages recibe solo `dist`):

    npx --yes wrangler@4.130.0 pages deploy landing/products/dist --project-name imba-products --branch main

Imba Planit es un concepto y está rotulado «Próximamente». Imba Console se ofrece por lista de espera. En Planit y Console no va contenido de grabación: eso es de Imba Context. `dist/` lleva `X-Robots-Tag: noindex` mientras el sitio sea una vista previa.
