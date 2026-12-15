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
// Keep cached copies of the original information pages working after the asset rename.
for (const suffix of ["-mark.png", ".webp"]) {
  await copyFile(join(target, "imba-context" + suffix), join(target, "hall-e" + suffix));
}

// Only the reviewed, silent demonstration belongs in the public build.
const reviewClip = "android-aa0fe4ce90800aaec09d64a6e991f37b.mp4";
await mkdir(join(target, "review"), { recursive: true });
await copyFile(join(here, "review-assets", reviewClip), join(target, "review", reviewClip));
