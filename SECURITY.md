# Security policy

## Reporting a vulnerability

Please don't open a public issue or pull request for a security problem.
Report it privately in one of these ways:

- On GitHub, open the **Security** tab of this repository and choose
  **Report a vulnerability**.
- Email reachout@dhivalabs.com with "ApiWorkbench security" in the subject.

Say what you found, how to reproduce it, which version you used, and what an
attacker could do with it. Leave out real passwords, keys and personal data.

## What happens next

- You get an answer within 3 days.
- The problem is fixed in private and released, and then published. You are
  credited if you want to be.

## Supported versions

Only the newest release gets security fixes.

## Of special interest

- Credentials sent to a server they were not meant for, or left in an export,
  a report or a log.
- Scripts: leaving the script sandbox, or running from an imported collection
  before the user allowed them.
- Imported files that read or write other files.
