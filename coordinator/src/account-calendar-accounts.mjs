import {normalizedEmail} from "./account-auth.mjs";
import {accountJSON} from "./account-meetings.mjs";

export async function calendarAccounts(request, db, userId) {
  const list = db.prepare("SELECT email FROM account_calendar_accounts WHERE user_id=? ORDER BY email").bind(userId);
  if (request.method === "GET") {
    return accountJSON({emails: (await list.all()).results.map(row => row.email)});
  }
  if (!["PUT", "DELETE"].includes(request.method)) return accountJSON({error: "method_not_allowed"}, 405);
  let email;
  try { email = normalizedEmail((await request.json()).email); }
  catch { return accountJSON({error: "invalid_email"}, 400); }
  // Membership is an owner's scheduling preference. It grants neither a Google token nor
  // access to any other Imba-Context user's account, even if they name the same calendar.
  const write = request.method === "PUT"
    ? db.prepare("INSERT INTO account_calendar_accounts (user_id,email) VALUES (?,?) ON CONFLICT DO NOTHING")
    : db.prepare("DELETE FROM account_calendar_accounts WHERE user_id=? AND email=?");
  const [, rows] = await db.batch([write.bind(userId, email), list]);
  return accountJSON({emails: rows.results.map(row => row.email)});
}
