// RWA Studio (EVM): deploy the contracts and create / manage your own tokenized assets from the
// browser. Plain ES module, no build step (served by GitHub Pages).
//
// Testnets only, on purpose: deploying from a page is for learning, not for issuing real
// securities. `?local` uses anvil on 127.0.0.1:8545 with its unlocked dev account, so the whole
// flow can be tested without a wallet:  anvil  then open  index.html?local#studio

import {
  createPublicClient, createWalletClient, custom, http, parseUnits, formatUnits, keccak256, toHex,
  stringToHex, hexToString, isAddress, getAddress, BaseError, ContractFunctionRevertedError,
} from 'https://esm.sh/viem@2.21.54';
import { ARTIFACTS } from './evm/artifacts.js';

const LOCAL = new URLSearchParams(location.search).has('local');
const LOCAL_RPC = 'http://127.0.0.1:8545';
const LOCAL_ACCOUNT = '0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266'; // anvil dev account 0

const CHAINS = {
  31337: { name: 'Anvil (local)' },
  11155111: { name: 'Sepolia', explorer: 'https://sepolia.etherscan.io' },
  84532: { name: 'Base Sepolia', explorer: 'https://sepolia.basescan.org' },
  421614: { name: 'Arbitrum Sepolia', explorer: 'https://sepolia.arbiscan.io' },
  11155420: { name: 'OP Sepolia', explorer: 'https://sepolia-optimism.etherscan.io' },
  80002: { name: 'Polygon Amoy', explorer: 'https://amoy.polygonscan.com' },
};
const SEPOLIA_HEX = '0xaa36a7';

const STANDARDS = {
  erc7943: { label: 'ERC-7943 (uRWA)', kinds: ['stock', 'land', 'building'] },
  erc3643: { label: 'ERC-3643 (T-REX)', kinds: ['stock', 'land', 'building'] },
  erc1400: { label: 'ERC-1400 (partitions)', kinds: ['stock', 'land', 'building'] },
  erc4626: { label: 'ERC-4626 + 7540 vault', kinds: ['building'] },
};
const KIND_LABEL = { stock: 'Stock', land: 'Land', building: 'Storage building' };

const $ = (s, el = document) => el.querySelector(s);
const esc = (s) => String(s).replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
const S = { account: null, chainId: null, pub: null, wallet: null, store: null, selected: null };

// ------------------------------------------------------------------------------ storage

const storeKey = () => `rwa-studio:evm:${S.chainId}`;
function loadStore() {
  try { return JSON.parse(localStorage.getItem(storeKey())) ?? { shared: {}, assets: [] }; }
  catch { return { shared: {}, assets: [] }; }
}
function save() { localStorage.setItem(storeKey(), JSON.stringify(S.store)); }

// ------------------------------------------------------------------------------ chain helpers

function link(kind, value, text = value) {
  const ex = CHAINS[S.chainId]?.explorer;
  const short = text.length > 20 ? `${text.slice(0, 8)}…${text.slice(-6)}` : text;
  return ex ? `<a href="${ex}/${kind}/${value}" target="_blank" rel="noopener" title="${value}">${esc(short)}</a>`
    : `<code title="${value}">${esc(short)}</code>`;
}

function errText(e) {
  if (e?.code === 4001 || e?.cause?.code === 4001) return 'You rejected the request in your wallet.';
  if (e instanceof BaseError) {
    const rev = e.walk((x) => x instanceof ContractFunctionRevertedError);
    if (rev?.data?.errorName) return `Reverted: ${rev.data.errorName}(${(rev.data.args ?? []).map(String).join(', ')})`;
    return e.shortMessage ?? e.message;
  }
  return e?.message ?? String(e);
}

function log(html, cls = '') {
  const li = document.createElement('li');
  li.className = cls;
  li.innerHTML = html;
  $('#evm-log').prepend(li);
}

async function deploy(name, args, label) {
  const { abi, bytecode } = ARTIFACTS[name];
  const hash = await S.wallet.deployContract({ abi, bytecode, args, account: S.account, chain: null });
  log(`⏳ ${esc(label)}: ${link('tx', hash)}`);
  const rc = await S.pub.waitForTransactionReceipt({ hash });
  if (rc.status !== 'success') throw new Error(`${label} reverted`);
  log(`✅ ${esc(label)} at ${link('address', rc.contractAddress)}`, 'ok');
  return getAddress(rc.contractAddress);
}

async function send(address, name, functionName, args, label) {
  const { abi } = ARTIFACTS[name];
  // Simulate first: a revert shows its custom error name instead of a wallet failure.
  await S.pub.simulateContract({ address, abi, functionName, args, account: S.account });
  const hash = await S.wallet.writeContract({ address, abi, functionName, args, account: S.account, chain: null });
  log(`⏳ ${esc(label)}: ${link('tx', hash)}`);
  const rc = await S.pub.waitForTransactionReceipt({ hash });
  if (rc.status !== 'success') throw new Error(`${label} reverted`);
  log(`✅ ${esc(label)}`, 'ok');
  return rc;
}

const read = (address, name, functionName, args = []) =>
  S.pub.readContract({ address, abi: ARTIFACTS[name].abi, functionName, args });

async function approveUsdc(spender, amount) {
  const allowance = await read(S.store.usdc, 'TestUSDC', 'allowance', [S.account, spender]);
  if (allowance < amount) await send(S.store.usdc, 'TestUSDC', 'approve', [spender, amount], 'Approve tUSDC');
}

async function ensureShared(key, label, fn) {
  if (!S.store.shared[key]) { S.store.shared[key] = await fn(); save(); }
  else log(`↺ Reusing ${esc(label)} ${link('address', S.store.shared[key])}`);
  return S.store.shared[key];
}

async function requireVerified(addr) {
  if (!(await read(S.store.registry, 'IdentityRegistry', 'isVerified', [addr]))) {
    throw new Error(`${addr} is not KYC-verified in the registry. Register it under "Investors" first.`);
  }
}

// Busy-guard every button action and surface errors in the log.
function action(btn, fn) {
  btn.onclick = async () => {
    if (!S.account) return log('Connect first.', 'err');
    btn.disabled = true;
    try { await fn(); } catch (e) { log(`❌ ${esc(errText(e))}`, 'err'); console.error(e); }
    finally { btn.disabled = false; renderAll(); }
  };
}

// ------------------------------------------------------------------------------ wallets

const wallets = new Map();
window.addEventListener('eip6963:announceProvider', (e) => {
  const { info, provider } = e.detail ?? {};
  if (!info?.uuid || !provider?.request || wallets.has(info.uuid)) return;
  wallets.set(info.uuid, { info, provider });
});
window.dispatchEvent(new Event('eip6963:requestProvider'));

async function connect() {
  if (LOCAL) {
    const t = http(LOCAL_RPC);
    S.pub = createPublicClient({ transport: t, pollingInterval: 300 });
    S.wallet = createWalletClient({ account: LOCAL_ACCOUNT, transport: t });
    return connected(LOCAL_ACCOUNT, Number(await S.pub.getChainId()));
  }
  const list = [...wallets.values()];
  if (list.length > 1) return pickWallet(list);
  const provider = list[0]?.provider ?? window.ethereum;
  if (!provider?.request) return log('No browser wallet found. Install MetaMask or another EVM wallet.', 'err');
  return connectWith(provider);
}

function pickWallet(list) {
  const box = $('#evm-wallets');
  box.innerHTML = '';
  for (const { info, provider } of list) {
    const b = document.createElement('button');
    b.className = 'btn';
    b.textContent = info.name ?? 'Wallet';
    b.onclick = () => connectWith(provider).catch((e) => log(`❌ ${esc(errText(e))}`, 'err'));
    box.appendChild(b);
  }
}

async function connectWith(provider) {
  const [account] = await provider.request({ method: 'eth_requestAccounts' });
  let chainId = Number(await provider.request({ method: 'eth_chainId' }));
  if (!CHAINS[chainId]) {
    await provider.request({ method: 'wallet_switchEthereumChain', params: [{ chainId: SEPOLIA_HEX }] });
    chainId = 11155111;
  }
  provider.on?.('accountsChanged', () => location.reload());
  provider.on?.('chainChanged', () => location.reload());
  S.pub = createPublicClient({ transport: custom(provider), pollingInterval: 3000 });
  S.wallet = createWalletClient({ account, transport: custom(provider) });
  $('#evm-wallets').innerHTML = '';
  return connected(getAddress(account), chainId);
}

function connected(account, chainId) {
  if (!CHAINS[chainId]) return log(`Chain ${chainId} is not supported. Use a testnet or anvil.`, 'err');
  S.account = account;
  S.chainId = chainId;
  S.store = loadStore();
  log(`Connected ${link('address', account)} on ${esc(CHAINS[chainId].name)}`);
  renderCreateForm();
  renderAll();
}

// ------------------------------------------------------------------------------ setup

async function deployRegistry() {
  S.store.registry = await deploy('IdentityRegistry', [S.account], 'Deploy IdentityRegistry');
  S.store.shared = {}; // shared contracts point at the old registry
  save();
  await send(S.store.registry, 'IdentityRegistry', 'register', [S.account, 356], 'Verify my wallet (KYC)');
}

async function deployUsdc() {
  S.store.usdc = await deploy('TestUSDC', [], 'Deploy TestUSDC');
  S.store.shared = {};
  save();
  await send(S.store.usdc, 'TestUSDC', 'faucet', [], 'Faucet 10,000 tUSDC');
}

// ------------------------------------------------------------------------------ create asset

function formFields(kind, standard) {
  const f = [];
  if (kind === 'stock') {
    f.push(['name', 'Name', 'Tokenized Apple Inc.'], ['symbol', 'Symbol', 'tAAPL'], ['supply', 'Shares to issue', '1000']);
  } else if (kind === 'land') {
    f.push(['name', 'Parcel name', 'Plot L-1'], ['sqft', 'Area (sqft)', '100'],
      ['survey', 'Survey number', 'SY-42/1A'], ['deed', 'Deed reference (hashed on-chain)', 'Deed #2026/1188']);
    if (standard === 'erc3643') f.push(['maxPer', 'Max sqft per investor (0 = none)', '50']);
  } else {
    f.push(['name', 'Building name', 'Storage Block A'], ['symbol', 'Symbol', 'BLKA'],
      ['flats', 'Number of flats', '4'], ['rent', 'Monthly rent per flat (tUSDC)', '400']);
  }
  if (standard === 'erc3643') f.push(['blocked', 'Blocked country code (0 = none)', '408']);
  if (standard !== 'erc4626') f.push(['to', 'Issue to (KYC-verified)', S.account ?? '']);
  return f;
}

function renderCreateForm() {
  const std = $('#c-standard').value;
  const kindSel = $('#c-kind');
  const allowed = STANDARDS[std].kinds;
  for (const o of kindSel.options) o.disabled = !allowed.includes(o.value);
  if (!allowed.includes(kindSel.value)) kindSel.value = allowed[0];
  const kind = kindSel.value;
  $('#c-fields').innerHTML = formFields(kind, std).map(([k, l, d]) =>
    `<label>${esc(l)}<input data-k="${k}" value="${esc(d)}"></label>`).join('');
  $('#c-note').innerHTML = CREATE_NOTES[std][kind] ?? '';
}

const CREATE_NOTES = {
  erc7943: {
    stock: 'Deploys a new <code>URWA20</code> and mints the shares.',
    land: 'Mints a title NFT in the shared <code>URWA721</code> land registry (deployed on first use).',
    building: 'Adds the building to the shared <code>URWA1155</code> (deployed on first use); one token per flat.',
  },
  erc3643: {
    stock: 'Deploys ModularCompliance + T3643Token, wires the country and max-balance modules, mints. About 6 transactions.',
    land: 'A 0-decimal T3643Token with supply = sqft (1 token = 1 sqft), with an optional per-investor cap.',
    building: 'A 0-decimal T3643Token with supply = flats. Units are pooled: a unit is not a specific flat.',
  },
  erc1400: {
    stock: 'Issues a new partition in the shared SecurityToken1400 (deployed on first use).',
    land: 'Partition <code>LAND:…</code>; 1e18 units = 1 sqft.',
    building: 'Partition <code>BLDG:…</code>; 1e18 units = 1 flat.',
  },
  erc4626: { building: 'Deploys a BuildingVault. Then deposit tUSDC, acquire the building, and pay rent from "My assets".' },
};

function values(container) {
  const v = {};
  container.querySelectorAll('[data-k]').forEach((i) => { v[i.dataset.k] = i.type === 'checkbox' ? i.checked : i.value.trim(); });
  return v;
}

const addr = (s, what = 'address') => { if (!isAddress(s)) throw new Error(`Invalid ${what}: ${s}`); return getAddress(s); };
const num = (s, what) => { if (!/^\d+(\.\d+)?$/.test(s)) throw new Error(`${what} must be a number`); return s; };
const partitionOf = (prefix, code) => {
  const p = `${prefix}:${code}`.slice(0, 31);
  return stringToHex(p, { size: 32 });
};

async function createAsset() {
  if (!S.store.registry || !S.store.usdc) throw new Error('Deploy the IdentityRegistry and TestUSDC first (step 2).');
  const std = $('#c-standard').value;
  const kind = $('#c-kind').value;
  const v = values($('#c-fields'));
  const reg = S.store.registry;
  const usdc = S.store.usdc;
  const to = std === 'erc4626' ? S.account : addr(v.to, 'recipient');
  await requireVerified(to);
  const asset = { id: crypto.randomUUID(), standard: std, kind, name: v.name, symbol: v.symbol ?? '', createdAt: Date.now() };

  if (std === 'erc7943') {
    if (kind === 'stock') {
      asset.address = await deploy('URWA20', [v.name, v.symbol, reg, usdc, S.account], `Deploy ${v.symbol} (URWA20)`);
      await send(asset.address, 'URWA20', 'mint', [to, parseUnits(num(v.supply, 'Shares'), 18)], `Mint ${v.supply} ${v.symbol}`);
    } else if (kind === 'land') {
      asset.address = await ensureShared('land721', 'land registry (URWA721)', () => deploy('URWA721', [reg, S.account], 'Deploy land registry (URWA721)'));
      const parcel = { sqft: Number(num(v.sqft, 'Area')), surveyNumber: v.survey, deedHash: keccak256(toHex(v.deed)) };
      await send(asset.address, 'URWA721', 'createParcel', [to, parcel], `Mint title NFT for ${v.name}`);
      asset.parcelId = String(await read(asset.address, 'URWA721', 'parcelCount'));
      asset.sqft = parcel.sqft;
    } else {
      asset.address = await ensureShared('flats1155', 'flats contract (URWA1155)', () => deploy('URWA1155', [reg, usdc, S.account, ''], 'Deploy flats contract (URWA1155)'));
      const flats = BigInt(num(v.flats, 'Flats'));
      await send(asset.address, 'URWA1155', 'createBuilding', [to, v.name, flats, parseUnits(num(v.rent, 'Rent'), 6), 1n], `Create ${v.name} with ${flats} flats`);
      asset.buildingId = String(await read(asset.address, 'URWA1155', 'buildingCount'));
      asset.flats = Number(flats);
      asset.rent = v.rent;
    }
  } else if (std === 'erc3643') {
    const country = await ensureShared('countryModule', 'CountryRestrictModule', () => deploy('CountryRestrictModule', [reg, S.account], 'Deploy CountryRestrictModule'));
    const maxMod = await ensureShared('maxModule', 'MaxBalanceModule', () => deploy('MaxBalanceModule', [S.account], 'Deploy MaxBalanceModule'));
    const compliance = await deploy('ModularCompliance', [S.account], 'Deploy ModularCompliance');
    await send(compliance, 'ModularCompliance', 'addModule', [country], 'Add CountryRestrictModule');
    await send(compliance, 'ModularCompliance', 'addModule', [maxMod], 'Add MaxBalanceModule');
    if (Number(v.blocked) > 0) await send(country, 'CountryRestrictModule', 'setRestricted', [compliance, Number(v.blocked), true], `Block country ${v.blocked}`);
    if (kind === 'land' && Number(v.maxPer) > 0) {
      await send(maxMod, 'MaxBalanceModule', 'setMaxBalance', [compliance, BigInt(v.maxPer)], `Cap ${v.maxPer} sqft per investor`);
      // The issuer's treasury holds the unsold plot, so the cap must not apply to it.
      await send(maxMod, 'MaxBalanceModule', 'setExempt', [compliance, S.account, true], 'Exempt issuer treasury from the cap');
    }
    const decimals = kind === 'stock' ? 18 : 0;
    const symbol = kind === 'land' ? `${v.name.replace(/\W/g, '').slice(0, 8).toUpperCase()}SQ` : v.symbol;
    asset.symbol = symbol;
    asset.address = await deploy('T3643Token', [v.name, symbol, decimals, reg, compliance, usdc, S.account], `Deploy ${symbol} (T3643Token)`);
    await send(compliance, 'ModularCompliance', 'bindToken', [asset.address], 'Bind token to compliance');
    const amount = kind === 'stock' ? parseUnits(num(v.supply, 'Shares'), 18) : BigInt(num(kind === 'land' ? v.sqft : v.flats, 'Supply'));
    await send(asset.address, 'T3643Token', 'mint', [to, amount], `Mint ${formatUnits(amount, decimals)} ${symbol}`);
    Object.assign(asset, { compliance, decimals, sqft: v.sqft, flats: v.flats, rent: v.rent });
  } else if (std === 'erc1400') {
    asset.address = await ensureShared('st1400', 'portfolio token (SecurityToken1400)', () =>
      deploy('SecurityToken1400', ['RWA Portfolio', 'RWAP', reg, usdc, S.account], 'Deploy portfolio token (SecurityToken1400)'));
    const prefix = { stock: 'STOCK', land: 'LAND', building: 'BLDG' }[kind];
    const code = kind === 'stock' ? v.symbol : v.name.replace(/\s+/g, '-');
    asset.partition = partitionOf(prefix, code);
    const units = kind === 'stock' ? v.supply : kind === 'land' ? v.sqft : v.flats;
    await send(asset.address, 'SecurityToken1400', 'issueByPartition', [asset.partition, to, parseUnits(num(units, 'Amount'), 18), '0x'],
      `Issue ${units} units of ${hexToString(asset.partition, { size: 32 }).replace(/\0/g, '')}`);
    Object.assign(asset, { sqft: v.sqft, flats: v.flats, rent: v.rent });
  } else {
    const n = S.store.assets.filter((a) => a.standard === 'erc4626').length + 1;
    asset.address = await deploy('BuildingVault', [usdc, v.name, v.symbol, reg, BigInt(n), S.account], `Deploy ${v.symbol} (BuildingVault)`);
    Object.assign(asset, { flats: v.flats, rent: v.rent });
  }
  S.store.assets.push(asset);
  S.selected = asset.id;
  save();
  log(`🎉 Created ${esc(KIND_LABEL[kind])} “${esc(asset.name)}” under ${esc(STANDARDS[std].label)}`, 'ok');
}

// ------------------------------------------------------------------------------ manage asset
//
// Each asset type gets a list of actions: { label, fields: [[key, label, default]], run(v) }.
// Read-only facts come from `facts(asset)`.

const usd = (x) => parseUnits(num(x, 'Amount'), 6);
const fmtUsd = (x) => `${Number(formatUnits(x, 6)).toLocaleString()} tUSDC`;

function actionsFor(a) {
  const me = S.account;
  const A = a.address;
  if (a.standard === 'erc7943' && a.kind === 'stock') return [
    { label: 'Transfer', fields: [['to', 'To'], ['amount', 'Shares', '10']], run: (v) => send(A, 'URWA20', 'transfer', [addr(v.to), parseUnits(num(v.amount, 'Shares'), 18)], `Transfer ${v.amount} ${a.symbol}`) },
    { label: 'Check canTransfer', fields: [['from', 'From', me], ['to', 'To'], ['amount', 'Shares', '1']], run: async (v) => log(`canTransfer → <b>${await read(A, 'URWA20', 'canTransfer', [addr(v.from), addr(v.to), parseUnits(v.amount, 18)])}</b>`) },
    { label: 'Freeze shares', fields: [['who', 'Holder'], ['amount', 'Frozen shares (overwrites)', '0']], run: (v) => send(A, 'URWA20', 'setFrozenTokens', [addr(v.who), parseUnits(num(v.amount, 'Shares'), 18)], `Freeze ${v.amount} ${a.symbol}`) },
    { label: 'Forced transfer', fields: [['from', 'From'], ['to', 'To'], ['amount', 'Shares', '1']], run: (v) => send(A, 'URWA20', 'forcedTransfer', [addr(v.from), addr(v.to), parseUnits(num(v.amount, 'Shares'), 18)], 'Forced transfer') },
    { label: 'Pay dividend', fields: [['amount', 'tUSDC total', '1000']], run: async (v) => { await approveUsdc(A, usd(v.amount)); await send(A, 'URWA20', 'payYield', [0n, usd(v.amount)], `Pay ${v.amount} tUSDC dividend`); } },
    { label: 'Claim dividend', fields: [], run: () => send(A, 'URWA20', 'claimYield', [0n], 'Claim dividend') },
  ];
  if (a.standard === 'erc7943' && a.kind === 'land') {
    const id = BigInt(a.parcelId);
    return [
      { label: 'Transfer title', fields: [['to', 'To']], run: (v) => send(A, 'URWA721', 'transferFrom', [me, addr(v.to), id], `Transfer parcel #${id}`) },
      { label: 'Freeze / unfreeze title', fields: [['who', 'Owner', me], ['frozen', 'Frozen (true/false)', 'true']], run: (v) => send(A, 'URWA721', 'setFrozenTokens', [addr(v.who), id, v.frozen === 'true'], `Set frozen=${v.frozen}`) },
      { label: 'Forced transfer (court order)', fields: [['from', 'Current owner'], ['to', 'To']], run: (v) => send(A, 'URWA721', 'forcedTransfer', [addr(v.from), addr(v.to), id], 'Forced transfer of title') },
    ];
  }
  if (a.standard === 'erc7943' && a.kind === 'building') {
    const fid = (f) => BigInt(a.buildingId) * 1000n + BigInt(num(f, 'Flat number'));
    return [
      { label: 'Sell a flat', fields: [['flat', 'Flat #', '1'], ['to', 'To']], run: (v) => send(A, 'URWA1155', 'safeTransferFrom', [me, addr(v.to), fid(v.flat), 1n, '0x'], `Transfer flat ${v.flat}`) },
      { label: 'Pay rent for a flat', fields: [['flat', 'Flat #', '1'], ['amount', 'tUSDC', a.rent ?? '400']], run: async (v) => { await approveUsdc(A, usd(v.amount)); await send(A, 'URWA1155', 'payYield', [fid(v.flat), usd(v.amount)], `Pay ${v.amount} tUSDC rent for flat ${v.flat}`); } },
      { label: 'Claim rent for a flat', fields: [['flat', 'Flat #', '1']], run: (v) => send(A, 'URWA1155', 'claimYield', [fid(v.flat)], `Claim rent for flat ${v.flat}`) },
      { label: 'Freeze a flat', fields: [['who', 'Holder'], ['flat', 'Flat #', '1'], ['amount', 'Units (0 = unfreeze)', '1']], run: (v) => send(A, 'URWA1155', 'setFrozenTokens', [addr(v.who), fid(v.flat), BigInt(num(v.amount, 'Units'))], `Freeze flat ${v.flat}`) },
      { label: 'Forced transfer of a flat', fields: [['from', 'From'], ['to', 'To'], ['flat', 'Flat #', '1']], run: (v) => send(A, 'URWA1155', 'forcedTransfer', [addr(v.from), addr(v.to), fid(v.flat), 1n], `Forced transfer of flat ${v.flat}`) },
    ];
  }
  if (a.standard === 'erc3643') {
    const amt = (x) => parseUnits(num(x, 'Amount'), a.decimals);
    return [
      { label: 'Transfer', fields: [['to', 'To'], ['amount', 'Amount', '1']], run: (v) => send(A, 'T3643Token', 'transfer', [addr(v.to), amt(v.amount)], `Transfer ${v.amount} ${a.symbol}`) },
      { label: 'Check canTransfer', fields: [['from', 'From', me], ['to', 'To'], ['amount', 'Amount', '1']], run: async (v) => log(`canTransfer → <b>${await read(A, 'T3643Token', 'canTransfer', [addr(v.from), addr(v.to), amt(v.amount)])}</b>`) },
      { label: 'Freeze partial tokens', fields: [['who', 'Holder'], ['amount', 'Amount', '1']], run: (v) => send(A, 'T3643Token', 'freezePartialTokens', [addr(v.who), amt(v.amount)], 'Freeze partial tokens') },
      { label: 'Freeze / unfreeze wallet', fields: [['who', 'Wallet'], ['frozen', 'Frozen (true/false)', 'true']], run: (v) => send(A, 'T3643Token', 'setAddressFrozen', [addr(v.who), v.frozen === 'true'], `Set wallet frozen=${v.frozen}`) },
      { label: 'Pause / unpause', fields: [['paused', 'Paused (true/false)', 'true']], run: (v) => send(A, 'T3643Token', v.paused === 'true' ? 'pause' : 'unpause', [], v.paused === 'true' ? 'Pause' : 'Unpause') },
      { label: 'Forced transfer', fields: [['from', 'From'], ['to', 'To'], ['amount', 'Amount', '1']], run: (v) => send(A, 'T3643Token', 'forcedTransfer', [addr(v.from), addr(v.to), amt(v.amount)], 'Forced transfer') },
      { label: 'Recover lost wallet', fields: [['lost', 'Lost wallet'], ['fresh', 'New wallet (verified)']], run: (v) => send(A, 'T3643Token', 'recoveryAddress', [addr(v.lost), addr(v.fresh)], 'Wallet recovery') },
      { label: a.kind === 'stock' ? 'Pay dividend' : 'Pay rent', fields: [['amount', 'tUSDC total', '1000']], run: async (v) => { await approveUsdc(A, usd(v.amount)); await send(A, 'T3643Token', 'payYield', [0n, usd(v.amount)], `Pay ${v.amount} tUSDC`); } },
      { label: 'Claim my share', fields: [], run: () => send(A, 'T3643Token', 'claimYield', [0n], 'Claim') },
    ];
  }
  if (a.standard === 'erc1400') {
    const P = a.partition;
    const key = BigInt(P);
    const amt = (x) => parseUnits(num(x, 'Amount'), 18);
    return [
      { label: 'Transfer by partition', fields: [['to', 'To'], ['amount', 'Units', '1']], run: (v) => send(A, 'SecurityToken1400', 'transferByPartition', [P, addr(v.to), amt(v.amount), '0x'], `Transfer ${v.amount} units`) },
      { label: 'Check canTransferByPartition', fields: [['from', 'From', me], ['to', 'To'], ['amount', 'Units', '1']], run: async (v) => {
        const [code, reason] = await read(A, 'SecurityToken1400', 'canTransferByPartition', [addr(v.from), addr(v.to), P, amt(v.amount), '0x']);
        log(`ERC-1066 code <b>${code}</b> ${esc(hexToString(reason, { size: 32 }).replace(/\0/g, '') || 'OK')}`);
      } },
      { label: 'Controller transfer', fields: [['from', 'From'], ['to', 'To'], ['amount', 'Units', '1']], run: (v) => send(A, 'SecurityToken1400', 'controllerTransferByPartition', [P, addr(v.from), addr(v.to), amt(v.amount), '0x', toHex('court order')], 'Controller transfer') },
      { label: 'Attach document', fields: [['name', 'Name', 'PROSPECTUS'], ['uri', 'URI', 'ipfs://…'], ['text', 'Content to hash', 'v1']], run: (v) => send(A, 'SecurityToken1400', 'setDocument', [stringToHex(v.name.slice(0, 31), { size: 32 }), v.uri, keccak256(toHex(v.text))], `Set document ${v.name}`) },
      { label: a.kind === 'stock' ? 'Pay dividend' : 'Pay rent', fields: [['amount', 'tUSDC total', '1000']], run: async (v) => { await approveUsdc(A, usd(v.amount)); await send(A, 'SecurityToken1400', 'payYield', [key, usd(v.amount)], `Pay ${v.amount} tUSDC`); } },
      { label: 'Claim my share', fields: [], run: () => send(A, 'SecurityToken1400', 'claimYield', [key], 'Claim') },
    ];
  }
  // ERC-4626 building vault
  const sh = (x) => parseUnits(num(x, 'Shares'), 18);
  return [
    { label: 'Deposit', fields: [['amount', 'tUSDC', '1000']], run: async (v) => { await approveUsdc(A, usd(v.amount)); await send(A, 'BuildingVault', 'deposit', [usd(v.amount), me], `Deposit ${v.amount} tUSDC`); } },
    { label: 'Acquire building (manager)', fields: [['seller', 'Seller'], ['amount', 'Price in tUSDC', '1000']], run: (v) => send(A, 'BuildingVault', 'acquire', [addr(v.seller), usd(v.amount)], `Acquire for ${v.amount} tUSDC`) },
    { label: 'Set appraisal (manager)', fields: [['amount', 'Property value in tUSDC', '1000']], run: (v) => send(A, 'BuildingVault', 'setPropertyValue', [usd(v.amount)], 'Set property value') },
    { label: 'Pay rent', fields: [['amount', 'tUSDC', String(Number(a.rent || 0) * Number(a.flats || 1) || 400)]], run: async (v) => { await approveUsdc(A, usd(v.amount)); await send(A, 'BuildingVault', 'payRent', [usd(v.amount)], `Pay ${v.amount} tUSDC rent`); } },
    { label: 'Request redeem', fields: [['shares', 'Shares', '1']], run: (v) => send(A, 'BuildingVault', 'requestRedeem', [sh(v.shares), me, me], `Request redeem of ${v.shares} shares`) },
    { label: 'Fulfil redeem (manager)', fields: [['controller', 'Investor', me], ['shares', 'Shares', '1']], run: (v) => send(A, 'BuildingVault', 'fulfillRedeem', [addr(v.controller), sh(v.shares)], 'Fulfil redemption') },
    { label: 'Claim redemption', fields: [['shares', 'Shares', '1']], run: (v) => send(A, 'BuildingVault', 'redeem', [sh(v.shares), me, me], `Claim ${v.shares} shares`) },
    { label: 'Transfer shares', fields: [['to', 'To'], ['shares', 'Shares', '1']], run: (v) => send(A, 'BuildingVault', 'transfer', [addr(v.to), sh(v.shares)], 'Transfer shares') },
  ];
}

async function facts(a) {
  const me = S.account;
  const A = a.address;
  if (a.standard === 'erc7943' && a.kind === 'stock') {
    const [bal, sup, fr, cl] = await Promise.all([read(A, 'URWA20', 'balanceOf', [me]), read(A, 'URWA20', 'totalSupply'), read(A, 'URWA20', 'getFrozenTokens', [me]), read(A, 'URWA20', 'claimableYield', [0n, me])]);
    return [['My shares', formatUnits(bal, 18)], ['Total supply', formatUnits(sup, 18)], ['My frozen shares', formatUnits(fr, 18)], ['My unclaimed dividends', fmtUsd(cl)]];
  }
  if (a.standard === 'erc7943' && a.kind === 'land') {
    const id = BigInt(a.parcelId);
    const [owner, p] = await Promise.all([read(A, 'URWA721', 'ownerOf', [id]), read(A, 'URWA721', 'parcels', [id])]);
    const frozen = await read(A, 'URWA721', 'getFrozenTokens', [owner, id]);
    return [['Parcel id', `#${id}`], ['Area', `${p[0]} sqft`], ['Survey number', p[1]], ['Owner', link('address', owner)], ['Title frozen', String(frozen)]];
  }
  if (a.standard === 'erc7943' && a.kind === 'building') {
    const b = BigInt(a.buildingId);
    const n = a.flats;
    const ids = Array.from({ length: n }, (_, i) => b * 1000n + BigInt(i + 1));
    const bals = await read(A, 'URWA1155', 'balanceOfBatch', [ids.map(() => me), ids]);
    const claims = await Promise.all(ids.map((id) => read(A, 'URWA1155', 'claimableYield', [id, me])));
    const owned = ids.map((id, i) => (bals[i] > 0n ? `#${i + 1}` : null)).filter(Boolean);
    const total = claims.reduce((s, x) => s + x, 0n);
    return [['Building id', `#${b}`], ['Flats', String(n)], ['Flats I own', owned.join(' ') || 'none'], ['My unclaimed rent', fmtUsd(total)], ['Rent per flat', `${a.rent} tUSDC / month`]];
  }
  if (a.standard === 'erc3643') {
    const [bal, sup, fr, wf, paused, cl] = await Promise.all([read(A, 'T3643Token', 'balanceOf', [me]), read(A, 'T3643Token', 'totalSupply'), read(A, 'T3643Token', 'getFrozenTokens', [me]), read(A, 'T3643Token', 'isFrozen', [me]), read(A, 'T3643Token', 'paused'), read(A, 'T3643Token', 'claimableYield', [0n, me])]);
    const unit = a.kind === 'land' ? ' sqft' : a.kind === 'building' ? ' flat-units' : '';
    return [['My balance', formatUnits(bal, a.decimals) + unit], ['Total supply', formatUnits(sup, a.decimals) + unit], ['My frozen tokens', formatUnits(fr, a.decimals)], ['My wallet frozen', String(wf)], ['Paused', String(paused)], ['My unclaimed yield', fmtUsd(cl)], ['Compliance', link('address', a.compliance)]];
  }
  if (a.standard === 'erc1400') {
    const P = a.partition;
    const [bal, sup, cl, parts] = await Promise.all([read(A, 'SecurityToken1400', 'balanceOfByPartition', [P, me]), read(A, 'SecurityToken1400', 'totalSupplyByPartition', [P]), read(A, 'SecurityToken1400', 'claimableYield', [BigInt(P), me]), read(A, 'SecurityToken1400', 'partitionsOf', [me])]);
    return [['Partition', `<code>${esc(hexToString(P, { size: 32 }).replace(/\0/g, ''))}</code>`], ['My units', formatUnits(bal, 18)], ['Partition supply', formatUnits(sup, 18)], ['My unclaimed yield', fmtUsd(cl)], ['My partitions (all assets)', String(parts.length)]];
  }
  const [ta, pv, cash, price, shares, pend, claim] = await Promise.all([
    read(A, 'BuildingVault', 'totalAssets'), read(A, 'BuildingVault', 'propertyValue'), read(A, 'BuildingVault', 'idleCash'),
    read(A, 'BuildingVault', 'convertToAssets', [10n ** 18n]), read(A, 'BuildingVault', 'balanceOf', [me]),
    read(A, 'BuildingVault', 'pendingRedeemRequest', [0n, me]), read(A, 'BuildingVault', 'claimableRedeemRequest', [0n, me]),
  ]);
  return [['NAV (totalAssets)', fmtUsd(ta)], ['Property value', fmtUsd(pv)], ['Idle cash', fmtUsd(cash)], ['Share price', `${formatUnits(price, 6)} tUSDC`], ['My shares', formatUnits(shares, 18)], ['Pending redeem', formatUnits(pend, 18)], ['Claimable redeem', formatUnits(claim, 18)]];
}

// ------------------------------------------------------------------------------ investors

function investorActions() {
  const R = S.store.registry;
  return [
    { label: 'Register investor (KYC)', fields: [['who', 'Wallet'], ['country', 'Country code (356 India, 840 USA)', '356']], run: (v) => send(R, 'IdentityRegistry', 'register', [addr(v.who), Number(num(v.country, 'Country'))], 'Register investor') },
    { label: 'Block / unblock', fields: [['who', 'Wallet'], ['blocked', 'Blocked (true/false)', 'true']], run: (v) => send(R, 'IdentityRegistry', 'setBlocked', [addr(v.who), v.blocked === 'true'], `Set blocked=${v.blocked}`) },
    { label: 'Check wallet', fields: [['who', 'Wallet']], run: async (v) => {
      const w = addr(v.who);
      const [ok, c] = await Promise.all([read(R, 'IdentityRegistry', 'isVerified', [w]), read(R, 'IdentityRegistry', 'countryOf', [w])]);
      log(`${link('address', w)} verified: <b>${ok}</b>, country ${c}`);
    } },
  ];
}

function renderActions(container, list) {
  container.innerHTML = '';
  for (const act of list) {
    const box = document.createElement('details');
    box.className = 'act';
    box.innerHTML = `<summary>${esc(act.label)}</summary><div class="act-body">${act.fields.map(([k, l, d = '']) =>
      `<label>${esc(l)}<input data-k="${k}" value="${esc(d)}" placeholder="${k === 'to' || k === 'who' || k === 'from' ? '0x…' : ''}"></label>`).join('')}<button class="btn primary">Run</button></div>`;
    action($('button', box), () => act.run(values(box)));
    container.appendChild(box);
  }
}

// ------------------------------------------------------------------------------ render

async function renderAll() {
  const st = S.store;
  $('#evm-account').innerHTML = S.account ? `${link('address', S.account)} on <b>${esc(CHAINS[S.chainId].name)}</b>` : 'Not connected';
  $('#evm-connect').textContent = S.account ? 'Reconnect' : LOCAL ? 'Use anvil dev account' : 'Connect wallet';
  if (!S.account) return;

  $('#evm-registry').innerHTML = st.registry ? link('address', st.registry) : '<span class="muted">not deployed</span>';
  $('#evm-usdc').innerHTML = st.usdc ? link('address', st.usdc) : '<span class="muted">not deployed</span>';
  if (st.usdc) {
    try { $('#evm-usdc-bal').textContent = fmtUsd(await read(st.usdc, 'TestUSDC', 'balanceOf', [S.account])); } catch { $('#evm-usdc-bal').textContent = '?'; }
  }
  const sharedNames = { land721: 'Land registry (URWA721)', flats1155: 'Flats (URWA1155)', st1400: 'Portfolio (ERC-1400)', countryModule: 'CountryRestrictModule', maxModule: 'MaxBalanceModule' };
  $('#evm-shared').innerHTML = Object.entries(st.shared).map(([k, a]) => `<li>${sharedNames[k]}: ${link('address', a)}</li>`).join('') || '<li class="muted">Deployed on first use.</li>';
  if (st.registry) renderActions($('#evm-investors'), investorActions());

  const list = $('#evm-assets');
  list.innerHTML = st.assets.length ? '' : '<p class="muted">No assets yet. Create one above.</p>';
  for (const a of st.assets) {
    const b = document.createElement('button');
    b.className = `asset-chip${a.id === S.selected ? ' on' : ''}`;
    b.innerHTML = `<b>${esc(a.name)}</b><span>${esc(KIND_LABEL[a.kind])} · ${esc(STANDARDS[a.standard].label)}</span>`;
    b.onclick = () => { S.selected = a.id; renderAll(); };
    list.appendChild(b);
  }
  const a = st.assets.find((x) => x.id === S.selected);
  const panel = $('#evm-manage');
  if (!a) { panel.hidden = true; return; }
  panel.hidden = false;
  $('#m-title').innerHTML = `${esc(a.name)} <span class="badge b-impl">${esc(STANDARDS[a.standard].label)}</span> ${link('address', a.address)}`;
  try {
    const f = await facts(a);
    $('#m-facts').innerHTML = f.map(([k, v]) => `<dt>${esc(k)}</dt><dd>${v}</dd>`).join('');
  } catch (e) { $('#m-facts').innerHTML = `<dt>Error</dt><dd>${esc(errText(e))}</dd>`; }
  renderActions($('#m-actions'), actionsFor(a));
}

function init() {
  if (!$('#evm-studio')) return;
  if (LOCAL) $('#evm-mode').textContent = `Local mode: anvil at ${LOCAL_RPC}, unlocked dev account, no wallet needed.`;
  $('#evm-connect').onclick = () => connect().catch((e) => log(`❌ ${esc(errText(e))}`, 'err'));
  action($('#evm-deploy-registry'), deployRegistry);
  action($('#evm-deploy-usdc'), deployUsdc);
  action($('#evm-faucet'), () => send(S.store.usdc, 'TestUSDC', 'faucet', [], 'Faucet 10,000 tUSDC'));
  action($('#evm-forget'), async () => {
    if (!confirm('Forget the contracts saved in this browser for this chain? On-chain contracts are not affected.')) return;
    S.store = { shared: {}, assets: [] }; save(); log('Cleared saved contracts for this chain.');
  });
  $('#c-standard').innerHTML = Object.entries(STANDARDS).map(([k, s]) => `<option value="${k}">${esc(s.label)}</option>`).join('');
  $('#c-kind').innerHTML = Object.entries(KIND_LABEL).map(([k, l]) => `<option value="${k}">${esc(l)}</option>`).join('');
  $('#c-standard').onchange = renderCreateForm;
  $('#c-kind').onchange = renderCreateForm;
  renderCreateForm();
  action($('#c-create'), createAsset);
  renderAll();
}

init();
