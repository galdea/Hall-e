# Imba Context calendar relay experiment

Isolated test support only. This is not connected to the account service or a shipping client. The Office 365 Outlook standard connector requires a suitable organizational Power Automate account and tenant policy. The counterpart is a private Apps Script with broad Google authorizations. No Azure subscription, SFTP connector or third-party sync provider is configured.

Run locally with Python 3 and Node 22.

    python3 -B verify.py
    node --test check.mjs

Only after consent, use package.py with a private JSON input and a fresh private output directory outside the checkout. See verify.py for a synthetic configuration. Use exactly two dedicated empty secondary calendars named Imba Cloud Test 1412. Use calendar IDs from their respective providers. Never reuse the output across users. No primary calendars. Limit to one to four authorized UTC intervals of at most an hour and a trial lifetime below three hours. Confirm ownership and forwarding rules before proceeding. No participant data, subjects or meeting URLs belong in the configuration.

The package contains a Power Automate import and a standalone Apps Script with manifest. Recurrence is five minutes on Microsoft and one minute on Google, subject to service limits and mail delays. Messages contain recoverable times and may be retained or forwarded. Do not treat sender checks as cryptographic authentication. Verify actual provider headers, Graph filtering and conditional deletion with synthetic appointments before considering any integration.

Delete synthetic originals while both jobs still run, confirm both secondary calendars are empty and verify an additional cycle. Stop the script, remove the temporary flow, revoke only trial grants and remove trial artifacts. Expiry stops processing and does not clean up remaining appointments. Never rely on expiry for cleanup. No production use or assumed support for personal Microsoft accounts.
