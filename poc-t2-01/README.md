# T2-01 PoC — `deal("token_price_trigger")` performs NO condition verification

**Result: PASS (vulnerable).** The EVM SDK sends the swapped `createAgreement`
transaction instead of refusing. Control (`price_trigger` with mismatched
data/value) correctly refuses and sends nothing.

## Target pinned

- `bull.mjs` version `2026-12-02-ece26823`, sha256
  `ece26823d5d76e2f85c4f53cb1754900e231d550010d9e0a80cfab46e95b488a`
  (221,017 bytes), re-downloaded fresh from `https://bull.family/sdk/bull.mjs`
  on 2026-12-04 and hash-verified before the run. The copy in this directory
  has the same sha256.
- No live funds, no real transactions, no keys: everything runs against a
  local stub HTTP server on `127.0.0.1` and stub wallet/chain clients.

## What the PoC shows

Requested: `deal("token_price_trigger", { payee, asset: "usdg", amount: "100",
token: 0x3333…3333, op: "above", price: "0.0002", priceIn: "eth" })` — pay
100 USDG when token `0x3333…` is above 0.0002 ETH.

The stub server (standing in for a malicious/compromised Bull server) returns
a `createAgreement` step whose single price condition is swapped — kind 7
(`CallGteHeld`), target `0x4444…4444`, value `1` — plus an extra `Attest`
condition naming attacker `0x5555…5555`. The SDK:

1. approves 100 USDG to the v5 Robinhood agreement contract, then
2. sends `createAgreement` to `0x68ea365b103f98392b1e5be9f38d4ad47b5178ed`
   with the swapped conditions, and returns agreement id `1`.

Decoded conditions actually sent (from `run.log`):

```json
[{"kind":7,"target":"0x4444444444444444444444444444444444444444","data":"0x","value":"1"},
 {"kind":1,"target":"0x5555555555555555555555555555555555555555","data":"0x","value":"0"}]
```

Two gaps in one run: the condition target/value are not verified, and there
is not even a condition-count check (the extra attacker-attest condition
passes too). The sibling template `price_trigger` DOES verify data+value —
the control run proves the SDK refuses a mismatch there with
"Bull SDK safety check failed: the price condition has another data or
threshold than you asked for." and sends nothing.

Threat model (same as paid #ff0a30dac4 $80 / #ebf8573acc $60): malicious or
compromised Bull server. The buyer locks funds in an agreement whose release
trigger differs from what they asked for (e.g. a threshold already true, so
funds release immediately). Funds at risk up to the agreement amount.

## How to run

```sh
cd ~/workspace/bull-bounty/poc-t2-01
npm install   # viem (only dependency)
node repro.mjs
```

Exit code 0 means: main test sent the swapped transaction AND the control
refused. `run.log` in this directory is the output of the last run
(2026-12-04 ~21:5x WIB, ETH spot ~$1,557).

## How the stub works

- `repro.mjs` starts a local HTTP server that answers
  `POST /api/v1/templates` with two steps (approve USDG, createAgreement),
  computing `termsHash` from the request's own `terms` and a small fee
  (~$0.055 of ETH, ~11x under the SDK's own fee cap) from the live
  Coinbase+Kraken ETH spot price — the same two-source rule the SDK uses.
- The stub `walletClient` records every `sendTransaction` and returns fake
  hashes; the stub `publicClient` returns a 10 ETH balance and a fabricated
  successful receipt carrying an `AgreementCreated` log (only for the
  createAgreement hash; the approve receipt carries no log, as on a real
  chain).
- One stub artifact worth knowing: an early version of the stub returned the
  `AgreementCreated` log for the approve receipt too, so the SDK counted 2
  created agreements and threw *after* sending. The swap had already been
  sent at that point — the throw was a counting artifact of the stub, not an
  SDK refusal. The fixed stub returns the log only for the create hash, and
  `deal()` now returns id `1` cleanly.

## No-dupe screen

Screened against `../payouts-2026-12-04.json` (153 paid): distinct from
#2d9a0a6229 (API ignores `priceIn` — server-side threshold miscalibration),
#1934727116 (`agree()` without conditions — different method, since fixed),
#7a07652938 (`planDigest` binding — settle-plan path). No paid item covers
SDK-side non-verification of `token_price_trigger` conditions.
