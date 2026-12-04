# Security policy

## Reporting a problem

If you find a security problem in these scripts, please report it privately instead of opening a public issue.
Examples: a script that writes an API key to disk or to a log, sends data somewhere it shouldn't, or makes a change without asking for confirmation.

Use **Report a vulnerability** on the [Security tab](https://github.com/JustinBulters/Meraki-API-Scripts/security) of this repository.
Describe which script and menu option is affected, what happens, and how to reproduce it.

You'll get an answer as soon as possible. This is a personal project, so there is no fixed response time.

## If your API key was exposed

A Meraki API key gives the same access as the Dashboard admin account it belongs to.
If a key was exposed (pasted somewhere, committed to git, left in a log), revoke it right away in the Dashboard
under **My profile → API access**, and generate a new one. Removing it from a file or from git history is not enough.

## Supported versions

Only the latest version on the `main` branch is supported.
