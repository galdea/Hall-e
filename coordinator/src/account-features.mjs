// One place for the env switches of ADR 0012 revision 3, imported by both the session response
// and the routes they gate, so a feature can never be advertised by one and refused by the other.
// Every switch is closed unless the operator opens it, the polarity ADR 0010 fixed for admission.

// The HTTPS origin share links and the sign-in callback are built from. Returns null when the
// operator has not configured one, which is why `shareLinks` stays false rather than minting a
// link nobody can open.
export function publicOrigin(env) {
  if (!URL.canParse(env.ACCOUNT_PUBLIC_ORIGIN)) return null;
  const origin = new URL(env.ACCOUNT_PUBLIC_ORIGIN);
  return origin.protocol === "https:" && origin.origin === env.ACCOUNT_PUBLIC_ORIGIN ? origin.origin : null;
}

// A share link is a public capability: it needs an origin to be reachable at and the operator's
// explicit "on". Off makes both the owner routes and `/s/*` answer 404, ADR 0012 revision 2 item 7.
export function shareLinksEnabled(env) {
  return env.ACCOUNT_SHARE_LINKS === "on" && Boolean(publicOrigin(env));
}

// The hosted MCP endpoint. It needs no origin: the client is told where to connect out of band.
export function mcpEnabled(env) {
  return env.ACCOUNT_MCP === "on";
}

// Photos are bytes, so the R2 binding decides. Unlike the two switches above this one is on unless
// the operator writes "off" (ADR 0012 revision 3 P1), and the library profile has no bucket at all.
export function meetingPhotosEnabled(env) {
  return Boolean(env.ACCOUNT_AUDIO) && env.ACCOUNT_MEETING_PHOTOS !== "off" && !env.ACCOUNT_LIBRARY_ONLY;
}

// Direct zero-config cloud transcription backed by the operator's ElevenLabs key (no R2 bucket needed),
// bounded per user/month to protect free-tier/beta credits while letting beta users start immediately.
export function directCloudTranscriptionEnabled(env) {
  return Boolean(String(env?.ACCOUNT_ELEVENLABS_KEY || "").trim()) && env?.ACCOUNT_DIRECT_TRANSCRIPTION !== "off";
}

// Multi-user shared projects capability. Closed by default; enabled explicitly via ACCOUNT_SHARED_PROJECTS="on".
export function sharedProjectsEnabled(env) {
  return env?.ACCOUNT_SHARED_PROJECTS === "on" && env?.IMBA_SHARED_PROJECTS_ENABLED !== "off";
}
