# Security policy

Countersign handles signatures, delivery addresses and one-time codes, so
we take reports seriously and handle them privately.

## Reporting a vulnerability

**Do not open a public issue.** Report it privately through GitHub's security
advisories: on this repository, open the **Security** tab and choose
**Report a vulnerability**. Include what you found, how to reproduce it, the
version or commit, and the impact you expect.

You will get an acknowledgement within three business days. We will work
with you on a fix and a disclosure date, and credit you in the advisory
unless you ask us not to.

## Supported versions

Until 1.0, only the latest release (and, before the first release, the latest
commit on `main`) receives security fixes.

## Scope

In scope: anything in this repository's `lib/`, including token, code and
address handling, the database schema and migrations, and the behaviours'
contracts. The demo app in `examples/demo` is for local use only and is not
hardened for production; report a problem there only if a real host would
copy it.
