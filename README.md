# OneOfficeAutomation uptime check

Every 10 minutes a GitHub Actions run checks the public websites:

- the addresses in [`checks.txt`](checks.txt): status code (and, where given, text on the page);
- the HTTPS certificates in [`certs.txt`](certs.txt): at least 14 days left.

A failure is checked again a minute later before it counts.

## When something is down

- An issue labelled **outage** is opened here, titled with what failed. GitHub e-mails everyone watching this repository.
- While the outage lasts, a comment is added only when the list of failures changes.
- When everything passes again, the issue is closed with a note.
- The run itself also shows as failed under **Actions**.

## Changing it

- Add or remove a check: edit `checks.txt` or `certs.txt`.
- Run it now: **Actions → Uptime → Run workflow**.
- Stop it: **Actions → Uptime → ⋯ → Disable workflow**.
- `keepalive.yml` makes one small commit a month, because GitHub switches off schedules in repositories with no activity for 60 days.

Only public addresses live here; no secrets.
