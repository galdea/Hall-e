import { copyFile, mkdir, rm } from "node:fs/promises";
import { fileURLToPath } from "node:url";
import { join } from "node:path";

const here = fileURLToPath(new URL(".", import.meta.url));
const target = join(here, "dist");
await rm(target, { recursive: true, force: true });
await mkdir(join(target, "privacidad"), { recursive: true });
for (const name of ["index.html", "privacidad/index.html", "estilo.css", "_headers"]) {
  await copyFile(join(here, "public", name), join(target, name));
}
for (const name of ["imba-context.webp", "imba-context-mark.png"]) {
  await copyFile(join(here, "../public/assets", name), join(target, name));
}
