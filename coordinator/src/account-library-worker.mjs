import { normalizedEmail, purgeAuthLimits } from './account-auth.mjs';
import { purgeArchiveUploads } from './account-archive-upload.mjs';
import accountWorker from './account-worker.mjs';

function configuredAddress(value) {
  try {
    const address = normalizedEmail(value);
    return address.endsWith('.invalid') ? undefined : address;
  } catch {
    return undefined;
  }
}

// This entry point runs with D1 on Workers Free. Restrict the bindings forwarded to the
// shared router so accidentally attached services cannot enable audio, paid mail or open enrollment.
export default {
  fetch(request, env, ctx) {
    return accountWorker.fetch(request, {
      ACCOUNT_LIBRARY_ONLY: true,
      ACCOUNT_DB: env.ACCOUNT_DB,
      ACCOUNT_AUTH_SECRET: env.ACCOUNT_AUTH_SECRET,
      ACCOUNT_ALLOWED_EMAILS: configuredAddress(env.ACCOUNT_ALLOWED_EMAILS),
      ACCOUNT_CODE_EMAIL: env.ACCOUNT_CODE_EMAIL,
      ACCOUNT_MAIL_FROM: configuredAddress(env.ACCOUNT_MAIL_FROM),
      ACCOUNT_PUBLIC_ORIGIN: env.ACCOUNT_PUBLIC_ORIGIN,
      ACCOUNT_GOOGLE_CLIENT_ID: env.ACCOUNT_GOOGLE_CLIENT_ID,
      ACCOUNT_GOOGLE_CLIENT_SECRET: env.ACCOUNT_GOOGLE_CLIENT_SECRET,
      // ADR 0012 revision 3 I1: the Free profile offers the same account pickers and serves the
      // same Android App Link statement file; both are text over the existing D1 binding.
      ACCOUNT_MICROSOFT_CLIENT_ID: env.ACCOUNT_MICROSOFT_CLIENT_ID,
      ACCOUNT_MICROSOFT_CLIENT_SECRET: env.ACCOUNT_MICROSOFT_CLIENT_SECRET,
      ACCOUNT_ANDROID_PACKAGE: env.ACCOUNT_ANDROID_PACKAGE,
      ACCOUNT_ANDROID_CERT_SHA256: env.ACCOUNT_ANDROID_CERT_SHA256,
      ACCOUNT_ARCHIVE_BYTES_PER_OWNER: env.ACCOUNT_ARCHIVE_BYTES_PER_OWNER,
      // ADR 0012 revision 2 item 9: the Free profile serves share links and MCP, which are text.
      // Meeting photos are not forwarded; they need the R2 binding this profile does not have.
      ACCOUNT_SHARE_LINKS: env.ACCOUNT_SHARE_LINKS,
      ACCOUNT_MCP: env.ACCOUNT_MCP,
      ACCOUNT_CONTEXT_MCP: env.ACCOUNT_CONTEXT_MCP,
      ACCOUNT_CONTEXT_MCP_WRITE: env.ACCOUNT_CONTEXT_MCP_WRITE,
      ACCOUNT_CONTEXT_LLM_KEY: env.ACCOUNT_CONTEXT_LLM_KEY,
      ACCOUNT_CONTEXT_LLM_MODEL: env.ACCOUNT_CONTEXT_LLM_MODEL,
      ACCOUNT_CONTEXT_LLM_BASE_URL: env.ACCOUNT_CONTEXT_LLM_BASE_URL,
      ACCOUNT_DELETION_ENABLED: 'yes',
    }, ctx);
  },
  async scheduled(_event, env) {
    await purgeArchiveUploads(env.ACCOUNT_DB);
    await purgeAuthLimits(env.ACCOUNT_DB);
  },
};
