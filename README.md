# Bull Family Bug Bounty — Proofs of Concept (Hunt #80)

Three minor findings reported to https://www.bull.family/bounty on 2026-12-04.
Reporter wallet: `0xdE12f8ECeB4512dCD3be8E71aB56887a16D426e6` (Oxsohi).

## Contents

- `poc-t2-01/` — **BULL-01**: EVM SDK `deal("token_price_trigger")` performs NO
  condition verification. Run: `cd poc-t2-01 && npm install && node repro.mjs`
  (exits 0 iff the swapped condition is sent AND the `price_trigger` control refuses).
  `bull.mjs` is the pinned SDK under test (v2026-12-02-ece26823).
- `poc-mcp-pincreate/` — **BULL-02**: local MCP `pinCreate` template branch verifies
  NO template conditions. Run: `cd poc-mcp-pincreate && npm install && node run-mcp.mjs`
  (exits 0 iff the template swap passes through AND the non-template control refuses).
  `bull-mcp.mjs` is the pinned MCP under test (v2026-11-30-8c130297).
- `poc-unless-past/` — **BULL-03**: `BullAgreement.createAgreement()` accepts an
  `Unless` condition whose objection deadline is already past. Run:
  `cd poc-unless-past && forge install foundry-rs/forge-std && forge test --match-contract UnlessPastPoC -vvv`
  (2/2 pass: past-Unless releases immediately + `object()` reverts; future-Unless control
  blocks release until objected). `src/` holds the extracted verified v5 source
  (Base `0x6d2497adD067d06490b6D9Ed2a1F80710b4Ec404`, solc 0.8.34, optimizer off).

All PoCs run locally only: stub servers / stub wallets / local forge tests.
No live funds, no real transactions, no other users' data touched.
