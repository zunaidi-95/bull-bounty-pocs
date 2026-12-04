# PoC — MCP `pinCreate` template branch does not verify `token_price_trigger` conditions

**Target:** `bull-mcp.mjs` version `2026-11-30-8c130297`
(`https://bull.family/mcp/bull-mcp.mjs`, sha256
`8c13029785231cf0786e22789520f3d065efc8bb68f4b7c2a7302919cd16e9f8`,
identical to the pinned copy in `~/workspace/bull-bounty/src/bull-mcp.mjs`).
Node v24.22.1, viem 2.58.10.

## Claim

For `bull_agreement_from_template` (`tpl=true`), the local MCP's `pinCreate`
(`bull-mcp.mjs` ~lines 461–524) checks only asset, total ≤ `want*n+n`,
approvals, payee membership and expiry — it never reads `a.template` and
never compares the returned conditions with the requested template fields.
The non-template branch (`!tpl`) DOES verify payee/amount/expiry/termsHash/
condition count and per-condition kind/target/quorum voters+k/dealId/time.
So a hostile server answer to a template call passes the MCP's guard
unchanged. This is the MCP-side instance of the T2-01 root cause (EVM SDK
`deal("token_price_trigger")` performs no condition verification).

## Method

Local only, no live funds, no real transactions. A stub *remote* MCP
(`stub-server.mjs`) answers the local MCP's `POST /api/mcp` JSON-RPC
`tools/call` for `bull_agreement_from_template` directly (the tool is public,
so no signature round-trip) with two steps — approve 100 USDG, then
`createAgreement` — except the condition is **swapped**:

- requested: watch token `0x3333…3333` above `0.0002 ETH` (1 condition);
- returned: kind 7 (`CallGteHeld`) target `0x4444…4444`, value `1`, PLUS an
  extra kind-1 `Attest` condition naming attacker `0x5555…5555`.

`run-mcp.mjs` spawns the real local MCP with `BULL_URL` pointed at the stub
and a fresh random burner key (never funded) and issues the tool call over
stdin/stdout JSON-RPC, then decodes the returned `createAgreement` calldata.

Control (same run): `bull_agreement_create` with conditions
`[{type:"attest", by: 0x6666…6666}]`, server returns attest by
`0x7777…7777`. The non-template branch must refuse this.

## Run

```sh
cd ~/workspace/bull-bounty/poc-mcp-pincreate
npm install   # viem
node run-mcp.mjs
```

## Result (2026-12-04, exit 0)

Main — **VULNERABLE**: `pinCreate` passed the swapped template answer through
unchanged. Decoded conditions in the returned `createAgreement`:

```json
[{"kind":7,"target":"0x4444444444444444444444444444444444444444","data":"0x","value":"1"},
 {"kind":1,"target":"0x5555555555555555555555555555555555555555","data":"0x","value":"0"}]
```

Control — **PASSES**: the non-template mismatch was refused:

```json
{"REFUSED_BY_BULL_MCP": "condition 0 has another target than you asked for.",
 "warning": "Do NOT send any transaction from this answer: it does not match what you asked for."}
```

So the harness discriminates and the gap is specific to the template branch.
In fact the gap is template-general: the `tpl` branch verifies NO template's
conditions (e.g. an `arbiter_escrow` answer naming a different arbiter also
passes) — the PoC uses `token_price_trigger` because that is the T2-01 case.

## No-dupe screen

No paid item covers MCP `pinCreate` template conditions. Neighbours checked:
#2d9a0a6229 (API ignores `priceIn`), #1934727116 (`agree()` without
conditions), #7a07652938 (`planDigest` binding) — different method/root cause.

## Verdict

Survivor, minor. Honest ceiling $25, most likely $5 (same logic as T2-01;
recent SDK minors all paid $5). Full write-up in
`~/workspace/bull-bounty/tracks/T2-followup.md` (Job 2c).

## Files

- `bull-mcp.mjs` — pinned target (sha256-verified)
- `stub-server.mjs` — stub remote MCP (`POST /api/mcp`, `GET /api/v1`)
- `run-mcp.mjs` — driver (spawns the MCP, main test + control, prints verdict)
- `run.log` — last run output (exit 0)
- `package.json`, `node_modules/` — viem 2.58.10
