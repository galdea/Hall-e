# Connect calendars and meeting invitations

After signing in to Imba-Context on a Mac, choose **Add Google account** for each Google account you want in your schedule. Choose **Continue** to open Imba-Context. You can add or disconnect accounts later in **Settings → Account**.

## Show calendars from Apple Calendar

1. In **Settings → Account**, expand **Calendars from Apple Calendar** and click **Open Internet Accounts**.
2. Add **Google** for Gmail or Google Workspace, or **Microsoft Exchange** for a supported Outlook/Microsoft 365 work or school account. Sign in with the provider and enable **Calendars**. Existing accounts only need Calendars enabled.
3. Open Apple Calendar and confirm your meetings appear. Imba-Context can import calendars available there, including iCloud and supported other accounts. Signing into the standalone Outlook app does not automatically add its calendars to macOS. Personal Outlook.com or organization-restricted accounts may need a calendar subscription or another setup supported by Apple Calendar; this import uses Apple Calendar. Background protection has a separate Microsoft Graph connection when enabled.
4. Return to Imba-Context and click **Allow Calendar access**. macOS requests Full Access because EventKit has no read-only permission; this import only reads events.
5. Select the calendars you want. New calendars start **unselected**. Imba-Context imports meeting details, attendees, invitation responses, and recognized meeting links, then shows them in the workspace for project assignment and reminders.

**Teams meetings:** connect the Microsoft calendar that contains the invitation. Imba-Context recognizes Teams join links in the event URL, location, or notes. This does not connect Teams chat or read your mailbox.

macOS handles account passwords and sign-in. No Google Cloud or Microsoft Entra application registration is needed for this route. Your employer may restrict third-party calendar access. Imba-Context reads macOS's synchronized calendar cache, so first allow Apple Calendar to finish syncing. Calendar changes trigger a refresh; the existing periodic refresh remains in place.

Choose each calendar through one connection if you also connected your Google account directly. Provider identifiers can differ between connections, so duplicate detection cannot always merge both copies.

**Disconnect** removes Imba-Context's imported Mac-calendar cache and updates reminders; it leaves your macOS accounts and original events intact. Revoke Calendar permission in System Settings → Privacy & Security → Calendars if desired. Project assignments, generated notes, and recordings are separate local records and are retained.

See [Apple's account setup guide](https://support.apple.com/guide/mac-help/add-an-internet-account-mh43559/mac).

## Google Calendar in the account edition

Sign in to Imba-Context and connect the calendar account you want to use, then use **Add Google account** to include another one. Google asks for calendar consent separately from Imba-Context sign-in. Authorize each linked account on a new device. The combined schedule uses the accounts linked to that Imba-Context user. Select the day and choose the Google event row below the calendar. On submit, both clients check linked calendars and the account service reserves the time before the Google insert. On a Mac, the check also reads busy times from the Apple Calendar calendars selected for that Imba-Context account. If access was revoked, restore Calendar access or disconnect Mac calendars in Account settings. A meeting ending exactly when another begins is allowed. If availability cannot be verified, the app asks you to reconnect or retry. Google sends guest invitations on successful insert. External apps can still create or change Google events between an availability check and insertion. [Free/busy](https://developers.google.com/workspace/calendar/api/v3/reference/freebusy/query) · [Google event creation](https://developers.google.com/workspace/calendar/api/v3/reference/events/insert)

## Older developer builds with a custom Google client

This existing option remains available under **Settings → Account → Advanced Google client settings**. It connects a specific Google email to Imba-Context and starts with read access.

For developers testing a custom OAuth client in earlier builds:

1. Create a project in [Google Cloud Console](https://console.cloud.google.com/) and enable the **Google Calendar API**.
2. Configure the OAuth consent screen and add your accounts as test users when using testing mode. Testing-mode refresh tokens may expire.
3. Create an **OAuth client ID → Desktop app** and download its JSON.
4. Import the client JSON in Imba-Context, add your Google account, then select calendars in **Settings → Account → Calendars**.

Never commit client configuration or refresh tokens. Recording and transcription also work without a calendar account.

## Create a Google event from Imba-Context

On the Mac, click a date in the Today workspace calendar or the menu-bar **Month** grid. The meeting list below the calendar shows **New Google event** for that day, including days with no meetings. Click that row to open the editor. Choose a directly connected Google email, authorize writing for that account and choose a calendar. The Mac’s system Calendar connection can continue to supply the read-only agenda. A Google organizer needs the direct connection described above.

On Android, open **Órbita → Calendario**, tap the date, then tap **Nuevo evento de Google** in that day’s meeting list below the grid. Choose the device’s Google account and tap **Authorize**. The private Account calendar also has this action. Calendar permission lets Imba-Context identify the Google accounts with calendars on this phone. Google Play services obtains the selected account’s access token. The app checks its primary calendar identity before showing writable calendars.

Enter the event title, dates, times and time zone. For an all-day event, choose the first and last days, inclusive. Add an optional description and guest emails. **Create event and invite guests** submits directly to Google. For a shared calendar, the displayed Google email is the account exercising write permission and the selected calendar is the organizer calendar. The event follows each client’s calendar visibility and sync settings. Enable that calendar on the other device to see it there.

Google receives the selected calendar ID, event details and guest addresses. The insert uses an app-generated event ID, attendee emails and `sendUpdates=all`. Google handles invitation notifications. If the connection drops after submission, reopen the same organizer and check the saved request. Imba-Context looks up the original ID before a retry. The offline private-meeting queue continues to apply only to Imba-Context account meetings. [Google events.insert](https://developers.google.com/workspace/calendar/api/v3/reference/events/insert) · [Google event IDs and attendees](https://developers.google.com/workspace/calendar/api/guides/create-events)

### OAuth rollout

- Enable the Calendar API on the intended Google Cloud project. Register `https://www.googleapis.com/auth/calendar.events` on the consent screen. It covers delegated writable calendars as well as owned calendars. Calendar sharing, ACL administration and domain-wide delegation are unnecessary.
- On macOS, retain the existing Desktop client, PKCE loopback redirect and `calendar.readonly` grant. The editor requests the existing read scope and the event scope together when the user chooses **Authorize access**. Existing installations must grant the new scope separately for each organizer. The returned primary email and both grants must match before Imba-Context replaces that account’s Keychain refresh token.
- The private Mac upgrade can reuse the Desktop client previously imported on the same Mac when its client ID and Google endpoints match the release configuration. The package contains the public ID. On a clean Mac, the current Desktop registration rejects an exchange using the ID alone with `client_secret is missing`. Before distributing to new users, configure and implement a clean-install authorization flow, then verify connection and refresh on a Mac with no imported client. Google's native macOS SDK uses an iOS-type OAuth client, a reversed client-ID URL scheme and Apple signing for Keychain access. A web-server flow instead keeps exchange and refresh credentials on the service. [Native macOS setup](https://developers.google.com/identity/sign-in/ios/start-integrating) · [Web-server OAuth](https://developers.google.com/identity/protocols/oauth2/web-server)
- On Android, register an Android OAuth client for each shipped application ID and its actual signing-certificate SHA-1. Configure `app.halle.companion` with its distribution certificate (Play App Signing certificate for Play-distributed builds). QA variants use their actual IDs such as `app.halle.companion.preview` and `app.halle.companion.staging.preview` and the corresponding signing certificates. Request `calendar.calendarlist.readonly` and `calendar.events` through Google Play services. The package contains no Google server client secret and requests no server refresh token.
- For private testing, add the approved Google test users. For public distribution, complete the applicable Google OAuth verification for the new scopes, update the consent description and privacy disclosures, and confirm any Workspace administrator restrictions. Verify propagation and invitation delivery later using designated test accounts and recipients with explicit authorization. [Google scope reference](https://developers.google.com/workspace/calendar/api/auth) · [Android authorization setup](https://developer.android.com/identity/authorization)

## Protect busy times across accounts

When the account service enables this feature, open calendar protection in Mac calendar settings or the account screen on Android, iOS or Windows. On the latter three, finish setup in the browser. Use the same Imba account on each device. Connect each provider once for background access and select two to five primary calendars. A local Apple Calendar import alone cannot authorize the server.

Imba checks a rolling 21-day window. It creates private **Ocupado** blocks without meeting names, participant lists, reminders or meeting links. The service reads event details to recognize conflicts and its own blocks. It needs calendar access even with all devices off. It does not need mailbox access, forwarding rules or a personal automation.

After a cancellation, the provider's change notification starts a new check. Delivery can be delayed. A scheduled check also catches missed changes. Another meeting at the same time can keep you busy. If a provider cannot return a complete calendar, Imba retries instead of guessing which blocks to delete.

A busy time can still receive a direct invitation. The default shows conflicts in the protection settings. Automatic declines require explicit selection and are unavailable for mixed Outlook calendars by default. To change the set of calendars, turn protection off, let Imba remove its unmodified blocks, then change the selection. If you manually edited a block, review it before disconnecting. Turn protection off before removing a pilot seat or withdrawing provider access.

### Account service rollout

1. Back up the account database. Apply `coordinator/account-calendar-sync.sql` after the account and authentication tables, including on deployments that already have the earlier calendar tables. Verify the management table and session cascade. Keep `CALENDAR_SYNC` off until checks pass.
2. Register web callback URLs under the exact HTTPS `ACCOUNT_PUBLIC_ORIGIN` at `/calendar-sync/oauth/google/callback` and `/calendar-sync/oauth/outlook/callback`. Use the Imba web clients. Bind `ACCOUNT_GOOGLE_CLIENT_ID`, `ACCOUNT_GOOGLE_CLIENT_SECRET`, `ACCOUNT_MICROSOFT_CLIENT_ID`, `ACCOUNT_MICROSOFT_CLIENT_SECRET` and a separate `CALENDAR_TOKEN_ENCRYPTION_KEY` (32 random bytes encoded as unpadded base64url). Keep secrets server-side. Back up the key securely before enabling persistent grants.
3. Google needs OpenID, email and calendar.events. Microsoft needs an Imba multitenant registration supporting the intended accounts, delegated User.Read and Calendars.ReadWrite, OpenID, profile, email and offline_access. A tenant can restrict consent. Complete applicable provider verification and privacy disclosures before release.
4. Route the account and calendar paths on the same HTTPS origin. Allow provider POSTs to `/calendar-sync/hooks/google` and `/calendar-sync/hooks/outlook`. Keep scheduled maintenance running at least every five minutes. Verify the worker's request limits against representative calendars. Protect logs from OAuth parameters and authorization headers.
5. Use an isolated database with `CALENDAR_SYNC=on`, `CALENDAR_OUTLOOK_RESPONSES=off` and `CALENDAR_TRIAL_EVENTS` set to a JSON list of synthetic IDs only. With clients closed, verify create, move, cancel, removal latency and cleanup on both providers. Test a second Imba user with synthetic calendars in a separate multiuser staging setup. The pilot trial allowlist intentionally excludes members. Omit the trial variable entirely only for an approved unrestricted calendar deployment.
6. Roll out first to consenting users after the release gates. Verify that turning off protection removes blocks and subscriptions before disabling the worker. Disabling the worker alone leaves existing blocks behind.

### Prepare Outlook registration

From `coordinator`, run `node test-support/calendar-entra-registration.mjs "$ACCOUNT_PUBLIC_ORIGIN"` for the intended service. This prints a request body for [Microsoft Graph application creation](https://learn.microsoft.com/en-us/graph/api/application-post-applications?view=graph-rest-1.0). The command does not register an app or read credentials. Use an authorized Imba directory and keep test and production registrations separate. Use the web platform with code flow, delegated [Graph permissions](https://learn.microsoft.com/en-us/graph/permissions-reference) and the exact callback printed. Bind the returned application client ID and the web client secret through the worker secret store. Never distribute the secret in the apps. Individual customers only sign in and consent subject to their organization's policy.
