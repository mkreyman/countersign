# Changelog

All notable changes to this project are recorded here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the project
follows [Semantic Versioning](https://semver.org/); breaking changes are
allowed in 0.x and are marked **Breaking**.

## Unreleased (0.1.0-dev)

### Added

- The behaviours `Countersign.Host`, `Countersign.Signable` and
  `Countersign.Delivery`.
- `Countersign.Config`, validated by `Config.new!/1`.
- The schemas `Countersign.Request` (`signing_requests`) and
  `Countersign.Code` (`signing_codes`), created by the idempotent, versioned
  `Countersign.Migrations` (version 1), and `mix countersign.gen.migration`.
- `Countersign.Token`, `Countersign.Hint` and `Countersign.Crypto`.
- `Countersign.Requests`: `send/3`, `open/2`, `request_code/2`,
  `verify_code/3`, `consent/3`, `sign/3`, `deliver_link/3`, `link_url/2`,
  `verification_seconds/0`. A verified code lets the signer consent and
  sign for 30 minutes; a permanent delivery failure fails the request and
  frees its role; a superseded request is audited and notified.
- `Countersign.Config` `:sign_path` (default `"/sign"`), where the host
  mounts the signing page.
- The demo app in `examples/demo`.
