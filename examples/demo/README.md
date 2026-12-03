# Countersign demo

A small Phoenix app that signs agreements with Countersign, end to end.

```sh
mix setup
mix phx.server
```

Open http://localhost:4000, send the sample agreement to any address, then
open the link from the mailbox at http://localhost:4000/dev/mailbox, ask for
a code, enter it, agree, and sign.

Where the three behaviours live:

- `lib/demo/signing/host.ex` - `Countersign.Host`
- `lib/demo/signing/signable.ex` - `Countersign.Signable` over the `agreements` table
- `lib/demo/signing/delivery.ex` - `Countersign.Delivery` through Swoosh
- `lib/demo/signing.ex` - the `Countersign.Config`, built in one function

The signer's pages (`lib/demo_web/controllers/sign_controller.ex`) drive
`Countersign.Requests` directly; a later Countersign release ships them as
`Countersign.Web`.

Needs PostgreSQL 15 or later with a `postgres` user whose password is
`postgres` (see `config/dev.exs`).
