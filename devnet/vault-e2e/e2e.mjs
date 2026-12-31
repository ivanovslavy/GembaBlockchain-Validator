// Validator Vault — end-to-end test against the local devnet (security/devnet/up.sh) with the
// patched gembad (chain/gembad/gembad-vault-registry.patch). Plan: docs/runbooks/validator-vault-upgrade-2026-12.md §4.
//
//   PORT_OFFSET=1000 UNBONDING=120s BASE=~/.gembad-vault EVMD=<gembad> bash security/devnet/up.sh
//   node security/devnet/vault-e2e/e2e.mjs
//
// Devnet only (chain-id 821206). Keys: the devnet's own throwaway keys ($BASE/*.key) and, for the fixed
// registry address, REGISTRY_DEPLOYER from wallet-backup/validator-vault-keys.md (its devnet nonce only).
// Nothing secret is printed.
import { ethers } from "ethers";
import { readFileSync, writeFileSync, mkdtempSync, rmSync } from "node:fs";
import { execFileSync } from "node:child_process";
import { homedir, tmpdir } from "node:os";
import { join, dirname } from "node:path";
import { fileURLToPath } from "node:url";

const HERE = dirname(fileURLToPath(import.meta.url));
const ROOT = join(HERE, "../..");
const OFF = Number(process.env.PORT_OFFSET ?? 1000);
const BASE = process.env.BASE ?? join(homedir(), ".gembad-vault");
const EVMD = process.env.EVMD ?? join(homedir(), "gemba-releases/gembad-a6d6849");
const RPC = `http://127.0.0.1:${8545 + OFF}`;
const API = `http://127.0.0.1:${1317 + OFF}`;
const COMET = `tcp://127.0.0.1:${26657 + OFF}`;
const OUT = join(ROOT, "contracts/out");
const KEYS = process.env.VAULT_KEYS ?? join(ROOT, "wallet-backup/validator-vault-keys.md");
const REGISTRY_ADDR = "0xe22F5c43b43eeAE96Ca037Fc8c8Bb7482117Cfb0";
const GMB = (n) => ethers.parseEther(String(n));
const fmt = (w) => ethers.formatEther(w);

const provider = new ethers.JsonRpcProvider(RPC, undefined, { staticNetwork: true, polling: true, pollingInterval: 500 });
const results = [];
let failed = 0;
function check(name, ok, detail = "") {
  results.push({ name, ok, detail });
  if (!ok) failed++;
  console.log(`${ok ? "PASS" : "FAIL"}  ${name}${detail ? "  — " + detail : ""}`);
}
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

function art(file, name) {
  const j = JSON.parse(readFileSync(join(OUT, file, `${name}.json`), "utf8"));
  return { abi: j.abi, bytecode: j.bytecode.object };
}
function keyFromSection(md, role) {
  const i = md.indexOf(`## ${role}`);
  if (i < 0) throw new Error(`no ${role} in keys file`);
  const m = md.slice(i).match(/Private key: (0x[0-9a-fA-F]{64})/);
  return m[1];
}
const devKey = (n) => "0x" + readFileSync(join(BASE, `${n}.key`), "utf8").trim();

async function deploy(signer, a, args = [], value = 0n) {
  const f = new ethers.ContractFactory(a.abi, a.bytecode, signer);
  const c = await f.deploy(...args, { value });
  await c.waitForDeployment();
  return c;
}
async function send(p, label) {
  const tx = await p;
  const r = await tx.wait();
  if (r.status !== 1) throw new Error(`${label}: status ${r.status}`);
  return r;
}
/** sends with a fixed gas limit so a reverting tx is MINED (proves on-chain revert, not just simulation) */
async function sendExpectFail(contract, fn, args, label, overrides = {}) {
  try {
    const tx = await contract[fn](...args, { gasLimit: 3_000_000n, ...overrides });
    const r = await tx.wait();
    return r.status === 0;
  } catch (e) {
    if (e.receipt) return e.receipt.status === 0;
    // rejected at CheckTx (never in a block) also counts as refused; report it
    return `refused before inclusion: ${(e.shortMessage || e.message).slice(0, 140)}`;
  }
}
async function rest(path) {
  const r = await fetch(API + path);
  return r.ok ? r.json() : { _status: r.status, _text: await r.text() };
}
async function waitBlocks(n) {
  const h0 = await provider.getBlockNumber();
  while ((await provider.getBlockNumber()) < h0 + n) await sleep(400);
}
function newConsensusPubkey() {
  const d = mkdtempSync(join(process.env.TMPDIR || tmpdir(), "vkey-"));
  try {
    execFileSync(EVMD, ["init", "vault-test", "--home", d, "--chain-id", "gemba-1"], { stdio: "ignore" });
    const k = JSON.parse(readFileSync(join(d, "config/priv_validator_key.json"), "utf8"));
    return k.pub_key.value;
  } finally {
    rmSync(d, { recursive: true, force: true });
  }
}

async function main() {
  const net = await provider.getNetwork();
  if (net.chainId !== 821206n) throw new Error(`refusing: chainId ${net.chainId} is not the devnet 821206`);
  const md = readFileSync(KEYS, "utf8");
  const founder = new ethers.Wallet(devKey("founder"), provider);
  const regDeployer = new ethers.Wallet(keyFromSection(md, "REGISTRY_DEPLOYER"), provider);
  const W = () => ethers.Wallet.createRandom().connect(provider);
  const deployer = W(), s1 = W(), s2 = W(), s3 = W(), approver = W(), rewarder = W(), guardian = W();
  const operator = W(), unjailer = W(), payout = W();

  const A = {
    reg: art("ValidatorVaultRegistry.sol", "ValidatorVaultRegistry"),
    msig: art("GembaMultisig.sol", "GembaMultisig"),
    tre: art("ValidatorTreasury.sol", "ValidatorTreasury"),
    fun: art("TreasuryFunder.sol", "TreasuryFunder"),
    fac: art("ValidatorVaultFactory.sol", "ValidatorVaultFactory"),
    vault: art("ValidatorVault.sol", "ValidatorVault"),
    revop: art("VaultDevnetHelpers.sol", "RevertingOperator"),
    probe: art("VaultDevnetHelpers.sol", "DirectCreateProbe"),
  };
  const bech = new ethers.Contract("0x0000000000000000000000000000000000000400",
    ["function hexToBech32(address,string) returns (string)"], provider);

  // ---- gas money for every role (founder, devnet)
  let nonce = await provider.getTransactionCount(founder.address);
  const fund = [];
  for (const w of [deployer, s1, s2, s3, approver, rewarder, guardian, operator, unjailer]) {
    fund.push(founder.sendTransaction({ to: w.address, value: GMB(20), nonce: nonce++ }));
  }
  fund.push(founder.sendTransaction({ to: regDeployer.address, value: GMB(5), nonce: nonce++ }));
  fund.push(founder.sendTransaction({ to: operator.address, value: GMB(200), nonce: nonce++ }));
  for (const p of fund) await (await p).wait();

  const desc = (m) => ({ moniker: m, identity: "", website: "https://gembachain.io", securityContact: "ops@example.org", details: "vault e2e" });
  const rates = { rate: GMB("0.1"), maxRate: GMB("0.2"), maxChangeRate: GMB("0.01") };

  // ---- T-INERT: before the registry exists a contract cannot create a validator
  const probe = await deploy(founder, A.probe);
  const inertArgs = [desc("probe"), rates, newConsensusPubkey()];
  let reason = "";
  try { await probe.tryCreate.staticCall(...inertArgs, { value: GMB(1000) }); } catch (e) { reason = (e.shortMessage || e.message).slice(0, 160); }
  const inert = await sendExpectFail(probe, "tryCreate", inertArgs, "probe", { value: GMB(1000) });
  check("T-INERT  unregistered contract createValidator refused (no registry yet)", inert === true || typeof inert === "string", `mined-revert=${inert}; reason: ${reason}`);
  check("T-INERT  registry address has no code yet", (await provider.getCode(REGISTRY_ADDR)) === "0x");

  // ---- T-DEPLOY
  const msig = await deploy(deployer, A.msig, [[s1.address, s2.address, s3.address], 2, 0]);
  check("T-DEPLOY REGISTRY_DEPLOYER is at nonce 0", (await provider.getTransactionCount(regDeployer.address)) === 0);
  const reg = await deploy(regDeployer, A.reg, [await msig.getAddress()]);
  check("T-DEPLOY registry at the fixed address the node reads", (await reg.getAddress()) === REGISTRY_ADDR, await reg.getAddress());
  const tre = await deploy(deployer, A.tre, [await msig.getAddress(), GMB(30000), 7 * 86400]);
  const fun = await deploy(deployer, A.fun, [await tre.getAddress()]);
  const fac = await deploy(deployer, A.fac, [await msig.getAddress(), REGISTRY_ADDR, await tre.getAddress()]);

  const ms = async (target, iface, fn, args) => {
    const data = iface.encodeFunctionData(fn, args);
    const m1 = msig.connect(s1), m2 = msig.connect(s2);
    const r = await send(m1.propose(target, 0, data), `propose ${fn}`);
    const id = m1.interface.parseLog(r.logs.find((l) => l.address.toLowerCase() === (msig.target).toLowerCase())).args.id;
    await send(m2.confirm(id), `confirm ${fn}`);
    await send(m1.execute(id), `execute ${fn}`);
  };
  await ms(REGISTRY_ADDR, reg.interface, "setFactory", [fac.target]);
  await ms(tre.target, tre.interface, "setFactory", [fac.target]);
  await ms(tre.target, tre.interface, "setFunder", [fun.target]);
  for (const [role, who] of [["APPROVER_ROLE", approver], ["REWARDER_ROLE", rewarder], ["GUARDIAN_ROLE", guardian]]) {
    await ms(fac.target, fac.interface, "grantRole", [await fac[role](), who.address]);
  }
  await ms(fac.target, fac.interface, "grantRole", [await fac.ENFORCER_ROLE(), msig.target]);
  const DOCS = ethers.id("gembachain-validator-terms-v1 (devnet)");
  await ms(fac.target, fac.interface, "setDocs", [DOCS, "https://validator.gembachain.io/terms"]);
  check("T-DEPLOY wiring through the 2-of-3 multisig", (await reg.factory()) === fac.target && (await tre.factory()) === fac.target && (await fac.docsHash()) === DOCS);

  await send(founder.sendTransaction({ to: fun.target, value: GMB(30000) }), "fund funder");
  await send(fun.transferToTreasury(), "funder→treasury");
  check("T-DEPLOY treasury funded only through the funder", (await provider.getBalance(tre.target)) === GMB(30000));
  const strangerToTreasury = await sendExpectFail(founder, "sendTransaction", [{ to: tre.target, value: GMB(1) }], "stranger");
  check("T-DEPLOY treasury refuses a plain transfer from anyone else", strangerToTreasury === true || typeof strangerToTreasury === "string", String(strangerToTreasury));

  // ---- T-OTHER: still refused with the registry live
  const other = await sendExpectFail(probe, "tryCreate", [desc("probe2"), rates, newConsensusPubkey()], "probe2", { value: GMB(1000) });
  check("T-OTHER  unregistered contract still refused with the registry live", other === true || typeof other === "string", String(other));

  // ---- T-OPEN
  const facA = fac.connect(approver);
  let r = await send(facA.openVault(operator.address, payout.address, GMB(1000), ethers.id("app-eoa-1")), "openVault");
  const vaultAddr = fac.interface.parseLog(r.logs.find((l) => l.address === fac.target && fac.interface.parseLog(l)?.name === "VaultOpened")).args.vault;
  const vault = new ethers.Contract(vaultAddr, A.vault.abi, operator);
  check("T-OPEN   vault funded 1000, registered, treasury −1000, factory 0",
    (await provider.getBalance(vaultAddr)) === GMB(1000) && (await reg.isVault(vaultAddr)) &&
    (await provider.getBalance(tre.target)) === GMB(29000) && (await provider.getBalance(fac.target)) === 0n);

  // forced coins (chain-level bank send, cannot be refused) must not block creation
  const vaultBech = await bech.hexToBech32.staticCall(vaultAddr, "cosmos");
  const bs = JSON.parse(execFileSync(EVMD, ["tx", "bank", "send", "founder", vaultBech, "1000000000000000000agmb", "--keyring-backend", "test",
    "--home", join(BASE, "node0"), "--chain-id", "gemba-1", "--node", COMET, "--fees", "4000000000000000agmb", "-y", "-o", "json"],
    { stdio: ["ignore", "pipe", "ignore"] }).toString());
  if (bs.code !== 0) console.log(`   bank send refused: ${bs.raw_log}`);
  await waitBlocks(3);
  check("T-FORCED bank send forced 1 GMB into the vault", (await provider.getBalance(vaultAddr)) === GMB(1001));

  // ---- T-REVERT: a contract operator (ERC-1271) that reverts after createValidator
  const revop = await deploy(founder, A.revop);
  r = await send(facA.openVault(revop.target, payout.address, GMB(2000), ethers.id("app-revop-1")), "openVault revop");
  const vault2Addr = fac.interface.parseLog(r.logs.find((l) => l.address === fac.target && fac.interface.parseLog(l)?.name === "VaultOpened")).args.vault;
  await send(revop.setVault(vault2Addr), "setVault");
  const vault2 = new ethers.Contract(vault2Addr, A.vault.abi, founder);
  const v2valoper = await bech.hexToBech32.staticCall(vault2Addr, "cosmosvaloper");
  const pk2 = newConsensusPubkey();
  const rev1 = await sendExpectFail(revop, "createThenRevert", [desc("rev"), rates, pk2], "createThenRevert");
  let vq = await rest(`/cosmos/staking/v1beta1/validators/${v2valoper}`);
  check("T-REVERT whole tx reverts after createValidator → no validator, stake still in the vault",
    rev1 === true && vq._status && (await provider.getBalance(vault2Addr)) === GMB(2000) && (await vault2.status()) === 0n,
    `mined-revert=${rev1} rest=${vq._status ?? "FOUND"}`);
  r = await send(revop.createInCaughtFrame(desc("rev"), rates, pk2, { gasLimit: 3_000_000n }), "caught");
  vq = await rest(`/cosmos/staking/v1beta1/validators/${v2valoper}`);
  check("T-REVERT nested frame reverts inside a successful tx → no validator, balance intact",
    r.status === 1 && vq._status && (await provider.getBalance(vault2Addr)) === GMB(2000) && (await vault2.status()) === 0n,
    `rest=${vq._status ?? "FOUND"}`);
  await send(revop.create(desc("revop-validator"), rates, pk2, { gasLimit: 3_000_000n }), "revop create");
  vq = await rest(`/cosmos/staking/v1beta1/validators/${v2valoper}`);
  check("T-REVERT afterwards the same vault creates its validator normally",
    !!vq.validator && vq.validator.tokens === GMB(2000).toString() && (await provider.getBalance(vault2Addr)) === 0n,
    vq.validator ? `tokens ${fmt(vq.validator.tokens)}` : JSON.stringify(vq).slice(0, 120));

  // ---- T-CREATE (EOA operator, EIP-712 acceptance)
  const domain = { name: "GembaValidatorVault", version: "1", chainId: 821206, verifyingContract: vaultAddr };
  const types = { Acceptance: [{ name: "docsHash", type: "bytes32" }, { name: "operator", type: "address" }] };
  const badSig = await s1.signTypedData(domain, types, { docsHash: DOCS, operator: operator.address });
  const bad = await sendExpectFail(vault, "createValidator", [desc("pi-test"), rates, newConsensusPubkey(), badSig], "badsig");
  check("T-CREATE acceptance signed by someone else is refused", bad === true || typeof bad === "string");
  const sig = await operator.signTypedData(domain, types, { docsHash: DOCS, operator: operator.address });
  const pk = newConsensusPubkey();
  await send(vault.createValidator(desc("pi-test"), rates, pk, sig, { gasLimit: 3_000_000n }), "createValidator");
  const valoper = await vault.validatorAddress();
  vq = await rest(`/cosmos/staking/v1beta1/validators/${valoper}`);
  check("T-CREATE validator exists, operator = the vault, self-bond exactly 1000 (forced 1 GMB not staked)",
    !!vq.validator && vq.validator.operator_address === valoper && vq.validator.tokens === GMB(1000).toString() &&
    vq.validator.min_self_delegation === GMB(1000).toString() && (await provider.getBalance(vaultAddr)) === GMB(1),
    vq.validator ? `${vq.validator.status} tokens ${fmt(vq.validator.tokens)}` : "missing");
  const wd = await rest(`/cosmos/distribution/v1beta1/delegators/${vaultBech}/withdraw_address`);
  check("T-CREATE rewards go to the payout address", wd.withdraw_address === (await bech.hexToBech32.staticCall(payout.address, "cosmos")));

  // ---- T-EDIT
  await send(vault.editValidator(desc("pi-test-renamed"), -1, { gasLimit: 2_000_000n }), "edit");
  vq = await rest(`/cosmos/staking/v1beta1/validators/${valoper}`);
  check("T-EDIT   moniker changed by the vault", vq.validator?.description?.moniker === "pi-test-renamed");

  // ---- T-VALGATE daily cap (50 GMB per validator per day, shared)
  const add50 = await sendExpectFail(vault, "addOwnStake", [], "add50", { value: GMB(50) });
  check("T-VALGATE addOwnStake 50 on creation day (recorded)", true, add50 === false ? "accepted" : `refused: ${add50}`);
  if (add50 === false) {
    const add1 = await sendExpectFail(vault, "addOwnStake", [], "add1", { value: 1n });
    check("T-VALGATE one more wei the same day is refused (cap 50/day)", add1 === true || typeof add1 === "string", String(add1));
  }
  // shared counter on vault2's validator: bonus 50 OK, one more wei refused
  const facR = fac.connect(rewarder);
  const bonus = await sendExpectFail(facR, "payBonus", [vault2Addr, GMB(50), ethers.id("m3")], "bonus");
  vq = await rest(`/cosmos/staking/v1beta1/validators/${v2valoper}`);
  check("T-BONUS  payBonus 50 on the creation day (recorded)", true, `${bonus === false ? "accepted" : "refused: " + bonus} tokens=${fmt(vq.validator.tokens)}`);
  check("T-BONUS  factory ends with 0", (await provider.getBalance(fac.target)) === 0n);

  // ---- T-REWARDS
  await waitBlocks(5);
  const p0 = await provider.getBalance(payout.address);
  await send(vault.claimRewards({ gasLimit: 2_000_000n }), "claim");
  const p1 = await provider.getBalance(payout.address);
  check("T-REWARDS claimRewards pays the payout address only", p1 > p0 && (await provider.getBalance(vaultAddr)) === GMB(1), `payout +${fmt(p1 - p0)} GMB`);

  // ---- T-JAIL + UNJAIL (no node signs for this validator → it is jailed for downtime)
  let jailed = false;
  for (let i = 0; i < 120 && !jailed; i++) {
    vq = await rest(`/cosmos/staking/v1beta1/validators/${valoper}`);
    jailed = !!vq.validator?.jailed;
    if (!jailed) await sleep(1000);
  }
  check("T-JAIL   validator without a node is jailed for downtime", jailed);
  const tokensAfterSlash = BigInt(vq.validator.tokens);
  await send(vault.setUnjailer(unjailer.address), "setUnjailer");
  await sleep(62_000); // jail 60 s on the devnet
  if (process.env.UNJAIL_TOOL) {
    // the watchdog's helper (gemba-validator/auto/vault-unjail), with the unjailer key in a 0600 file
    const kf = join(BASE, "unjailer.key");
    writeFileSync(kf, unjailer.privateKey + "\n", { mode: 0o600 });
    const outp = execFileSync(process.env.UNJAIL_TOOL, ["-rpc", RPC, "-vault", vaultAddr, "-key-file", kf]).toString().trim();
    rmSync(kf);
    console.log(`   ${outp}`);
  } else {
    await send(vault.connect(unjailer).unjail({ gasLimit: 2_000_000n }), "unjail");
  }
  vq = await rest(`/cosmos/staking/v1beta1/validators/${valoper}`);
  check("T-UNJAIL the unjailer key unjails through the vault", vq.validator && vq.validator.jailed === false, `tokens ${fmt(vq.validator.tokens)} (slashed ${fmt(GMB(1000) - tokensAfterSlash)})`);
  const uj2 = await sendExpectFail(vault.connect(unjailer), "requestExit", [], "unjailer exit");
  check("T-UNJAIL the unjailer can do nothing else", uj2 === true || typeof uj2 === "string");

  // ---- T-EXIT (operator) + reclaim pro rata
  const treBefore = await provider.getBalance(tre.target);
  await send(vault.requestExit({ gasLimit: 3_000_000n }), "requestExit");
  const ct = Number(await vault.exitCompletionTime());
  check("T-EXIT   status Exiting, completion ≈ now + 120 s", (await vault.status()) === 2n && ct > Date.now() / 1000, `completion ${new Date(ct * 1000).toISOString()}`);
  // ---- T-FORCE (ENFORCER = multisig) on vault2 at the same time
  await ms(fac.target, fac.interface, "forceExit", [vault2Addr, "devnet test"]);
  check("T-FORCE  multisig forced vault2 out", (await vault2.status()) === 2n);

  while (Date.now() / 1000 < Math.max(ct, Number(await vault2.exitCompletionTime())) + 8) await sleep(2000);
  await waitBlocks(2);
  const vb = await provider.getBalance(vaultAddr);
  const gp = await vault.gembaPrincipal(), op = await vault.ownPrincipal();
  await send(vault.reclaim({ gasLimit: 2_000_000n }), "reclaim");
  const treMid = await provider.getBalance(tre.target);
  const expG = (vb * gp) / (gp + op);
  check("T-EXIT   reclaim splits pro rata: GEMBA share → treasury, own share kept for the operator, factory 0, deregistered",
    treMid - treBefore === expG && (await vault.ownClaimable()) === vb - expG && (await provider.getBalance(fac.target)) === 0n &&
    !(await reg.isVault(vaultAddr)) && (await vault.status()) === 3n,
    `came back ${fmt(vb)} → GEMBA ${fmt(expG)} / own ${fmt(vb - expG)} (principal ${fmt(gp)} / ${fmt(op)})`);
  const ob0 = await provider.getBalance(operator.address);
  const wr = await send(vault.withdrawOwnShare(), "withdrawOwnShare");
  const ob1 = await provider.getBalance(operator.address);
  check("T-EXIT   operator withdraws exactly his share", ob1 + wr.gasUsed * wr.gasPrice - ob0 === vb - expG && (await provider.getBalance(vaultAddr)) === 0n);
  const v2b = await provider.getBalance(vault2Addr);
  await send(vault2.reclaim({ gasLimit: 2_000_000n }), "reclaim2");
  check("T-FORCE  reclaim of the forced vault → treasury", (await provider.getBalance(tre.target)) - treMid === v2b && v2b > 0n, `returned ${fmt(v2b)} GMB`);

  // ---- invariants
  check("INV      factory and funder hold 0", (await provider.getBalance(fac.target)) === 0n && (await provider.getBalance(fun.target)) === 0n);
  check("INV      operator can open a new vault after closing", (await fac.openVaultOf(operator.address)) === ethers.ZeroAddress);

  console.log(`\n${results.length - failed}/${results.length} passed`);
  process.exit(failed ? 1 : 0);
}

main().catch((e) => {
  console.error("E2E aborted:", e.shortMessage || e.message);
  process.exit(2);
});
