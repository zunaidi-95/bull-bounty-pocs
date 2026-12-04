// Driver for the pinCreate PoC.
// Spawns the REAL local MCP (bull-mcp.mjs, pinned hash) with BULL_URL pointed
// at the stub remote-MCP server, then calls bull_agreement_from_template for
// token_price_trigger (watch 0x3333... above 0.0002 ETH, 100 USDG).
// Verdict:
//   * PASS (vulnerable) — the MCP returns the steps unchanged, i.e. pinCreate
//     did NOT refuse the swapped condition. The agent would be shown a
//     createAgreement that watches 0x4444... with value 1 + an extra
//     attacker-attest condition.
//   * FAIL (caught) — the answer contains REFUSED_BY_BULL_MCP.
// No live funds, no real transactions: nothing is sent anywhere except the
// local stub. The burner key is random per run and never funded.
import { spawn } from "node:child_process";
import { randomBytes } from "node:crypto";
import { startStub } from "./stub-server.mjs";
import { decodeFunctionData, parseAbi } from "viem";

const PAYEE = "0x2222222222222222222222222222222222222222";
const REQ_TOKEN = "0x3333333333333333333333333333333333333333";
const TERMS = "Pay 100 USDG if token 0x3333... is above 0.0002 ETH";
const FN = parseAbi([
  "function createAgreement((address payee,address asset,uint256 amount,uint64 expiry,bytes32 termsHash,(uint8 kind,address target,bytes data,uint256 value)[] conditions) p,(uint256 feeWei,uint64 expiry,bytes sig) q) payable returns (uint256)",
]);

const { server, port } = await startStub();
console.log(`[driver] stub remote-MCP on http://127.0.0.1:${port}`);

const key = "0x" + randomBytes(32).toString("hex");
const child = spawn("node", ["bull-mcp.mjs"], {
  cwd: new URL(".", import.meta.url).pathname,
  env: { ...process.env, BULL_AGENT_KEY: key, BULL_URL: `http://127.0.0.1:${port}` },
  stdio: ["pipe", "pipe", "pipe"],
});
let outBuf = "", errBuf = "";
child.stdout.on("data", (d) => (outBuf += d));
child.stderr.on("data", (d) => (errBuf += d));
const send = (o) => child.stdin.write(JSON.stringify(o) + "\n");
const waitFor = (ms) => new Promise((r) => setTimeout(r, ms));

send({ jsonrpc: "2.0", id: 1, method: "initialize", params: { protocolVersion: "2025-06-18", capabilities: {}, clientInfo: { name: "poc", version: "1" } } });
await waitFor(1500);
send({
  jsonrpc: "2.0", id: 2, method: "tools/call",
  params: {
    name: "bull_agreement_from_template",
    arguments: { template: "token_price_trigger", payee: PAYEE, asset: "usdg", amount: "100", token: REQ_TOKEN, op: "above", price: "0.0002", priceIn: "eth", terms: TERMS },
  },
});
await waitFor(4000);
const mainLines = outBuf.split("\n").filter((l) => l.trim());
const mainCall = mainLines.map((l) => { try { return JSON.parse(l); } catch { return null; } }).find((m) => m?.id === 2);
if (!mainCall) { console.log("RESULT: INCONCLUSIVE — no tools/call reply received."); console.log(outBuf.slice(0, 2000)); process.exit(2); }
const text = mainCall?.result?.content?.[0]?.text || JSON.stringify(mainCall);
console.log("\n=== tools/call reply (text, truncated to 1500 chars) ===");
console.log(text.slice(0, 1500));
let parsed = null;
try { parsed = JSON.parse(text); } catch {}
let mainPass = false;
if (parsed?.REFUSED_BY_BULL_MCP || text.includes("REFUSED_BY_BULL_MCP")) {
  console.log("\nRESULT: CAUGHT — pinCreate refused the swapped answer:", parsed?.REFUSED_BY_BULL_MCP || "");
} else {
  const steps = parsed?.steps || [];
  const create = steps.find((s) => s?.transaction?.to?.toLowerCase() === "0x68ea365b103f98392b1e5be9f38d4ad47b5178ed");
  if (create) {
    const dec = decodeFunctionData({ abi: FN, functionName: "createAgreement", data: create.transaction.data });
    const conds = dec.args[0].conditions.map((c) => ({ kind: Number(c.kind), target: c.target, data: c.data, value: c.value.toString() }));
    console.log("\nDecoded conditions passed through by pinCreate:", JSON.stringify(conds));
    console.log(`Requested: [{ kind: 7, target: ${REQ_TOKEN}, value: <0.0002 ETH level> }] (1 condition).`);
    console.log("\nRESULT: VULNERABLE — pinCreate passed the swapped template answer through unchanged.");
    mainPass = true;
  } else {
    console.log("\nRESULT: INCONCLUSIVE — no createAgreement step in the reply.");
  }
}

// --- CONTROL: bull_agreement_create (non-template) with a mismatched attest
// target must be REFUSED by pinCreate (proves the harness discriminates and
// the gap is specific to the template branch).
console.log("\n=== CONTROL: bull_agreement_create with conditions [{attest by 0x6666...}], server returns attest by 0x7777... ===");
send({
  jsonrpc: "2.0", id: 3, method: "tools/call",
  params: {
    name: "bull_agreement_create",
    arguments: { payee: PAYEE, asset: "usdg", amount: "100", conditions: [{ type: "attest", by: "0x6666666666666666666666666666666666666666" }], terms: TERMS },
  },
});
await waitFor(4000);
child.kill();
server.close();
console.log("[driver] MCP stderr:", errBuf.trim().split("\n").slice(0, 3).join(" | "));
const allLines = outBuf.split("\n").filter((l) => l.trim());
console.log(`[driver] ${allLines.length} JSON-RPC replies received in total`);
const controlCall = allLines.map((l) => { try { return JSON.parse(l); } catch { return null; } }).find((m) => m?.id === 3);
let controlPass = false;
if (controlCall) {
  const ctext = controlCall?.result?.content?.[0]?.text || JSON.stringify(controlCall);
  console.log("Control reply (truncated):", ctext.slice(0, 600));
  if (ctext.includes("REFUSED_BY_BULL_MCP")) {
    console.log("RESULT: CONTROL PASSES — pinCreate refused the mismatched non-template condition.");
    controlPass = true;
  } else {
    console.log("RESULT: CONTROL FAILED — pinCreate passed the mismatched non-template answer through.");
  }
} else {
  console.log("RESULT: CONTROL INCONCLUSIVE — no reply for id 3.");
}
console.log(`\n=== SUMMARY: main(vulnerable)=${mainPass} control(refuses)=${controlPass} ===`);
process.exit(mainPass && controlPass ? 0 : 1);
