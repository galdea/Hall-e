import {archiveTranscript} from "./account-archive.mjs";
import {documentTranscript} from "./account-import-upload.mjs";
import {importedTranscript} from "./account-import.mjs";
import {accountJSON} from "./account-meetings.mjs";
import {recordingDeletion, recordingTranscript} from "./account-recording.mjs";

const fail = (error, status) => accountJSON({error}, status);

// One path serves provider recordings and local-import copies; both queries are scoped to the
// owner. The five shapes a recording id can resolve to are all reached from here: a Mac transcript
// archive (D1 chunks), a chunked phone import document (D1 chunks), a provider transcript inline in
// D1, the same transcript held in R2 once it passes 512 KiB, and a small inline phone import.
export async function transcriptOf(env, ids) {
  const archive = await archiveTranscript(env, ids, "text");
  if (archive) return archive;
  const document = await documentTranscript(env, ids);
  if (document) return document;
  const recording = env.ACCOUNT_LIBRARY_ONLY ? null : await recordingTranscript(env, ids);
  const text = recording ?? (await importedTranscript(env, ids));
  if (text === null) return (await recordingDeletion(env.ACCOUNT_DB, ids)) ?? fail("not_found", 404);
  return new Response(text, {headers: {"Content-Type": "text/plain; charset=utf-8", "Cache-Control": "no-store"}});
}

// The same resolver for the surfaces that render the text rather than stream it: the public share
// page, its `.md`, and the MCP `get_transcript` tool. Null whenever this owner has no readable
// transcript under that recording id — absent, removed, or a chunk stream that broke mid-read —
// so no caller has to tell those apart and none of them can leak the difference.
export async function transcriptTextOf(env, ids) {
  try {
    const response = await transcriptOf(env, ids);
    if (!response.ok) return null;
    const text = await response.text();
    return text.length ? text : null;
  } catch {
    return null;
  }
}
