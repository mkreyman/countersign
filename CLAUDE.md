# Countersign: notes for coding agents

Read `CONTRIBUTING.md` before changing anything: its rules bind agents as they bind people.

- **Development and the checks CI runs:** CONTRIBUTING.md, "Development".
- **Rules the code keeps** (no global state, async tests, idempotent migrations, secrets never
  logged, the allowed dependencies): CONTRIBUTING.md, "Rules the code keeps".
- **A change a host also needs** (HomeCareBilling): package first, released, then the host takes
  the release. CONTRIBUTING.md, "Changes that also change a host application".
- **Releasing to Hex:** CONTRIBUTING.md, "Releasing". Publishing asks for the Hex account's
  two-factor code, which only the account owner has: prepare and tag the release, check out the tag
  (clean tree, `HEAD` equal to the tag), then ask the owner for a current code and publish with
  `echo <code> | mix hex.publish --yes`.
  Never guess a code and never retry a failed one in a loop.
