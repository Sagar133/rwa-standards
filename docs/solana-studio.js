// RWA Studio (Solana): be an issuer on the rwa_registry program. Create a settlement token,
// initialize your own registry, KYC investors, create Token-2022 assets (stocks, land, flats)
// and run them: issue, transfer through the KYC hook, freeze, forced transfer, rent.
//
// Every issuer gets their own config PDA ["config", wallet], so a shared deployment serves many
// issuers. Assets are read back from chain (no local storage needed).
//
// Wallets: Phantom / Solflare / Backpack, or a burner keypair kept in this browser for
// localnet and devnet testing only. `?local` defaults to localnet.

const DEPS = '?deps=@solana/web3.js@1.99.0';
const web3 = await import(`https://esm.sh/@solana/web3.js@1.99.0`);
const spl = await import(`https://esm.sh/@solana/spl-token@0.4.15${DEPS}`);
const anchor = await import(`https://esm.sh/@coral-xyz/anchor@0.31.1${DEPS}`);
const { Buffer } = await import('https://esm.sh/buffer@6.0.3');

const { Connection, Keypair, PublicKey, Transaction, LAMPORTS_PER_SOL } = web3;
const { TOKEN_2022_PROGRAM_ID, TOKEN_PROGRAM_ID } = spl;
const { BN } = anchor;

const REGISTRY_IDL = await (await fetch('./solana/rwa_registry.json')).json();
const HOOK_IDL = await (await fetch('./solana/rwa_transfer_hook.json')).json();
const REGISTRY_ID = new PublicKey(REGISTRY_IDL.address);
const HOOK_ID = new PublicKey(HOOK_IDL.address);

const CLUSTERS = {
  localnet: { name: 'Localnet', url: 'http://127.0.0.1:8899', explorer: (k, v) => `https://explorer.solana.com/${k}/${v}?cluster=custom&customUrl=http%3A%2F%2F127.0.0.1%3A8899` },
  devnet: { name: 'Devnet', url: 'https://api.devnet.solana.com', explorer: (k, v) => `https://explorer.solana.com/${k}/${v}?cluster=devnet` },
};
const LOCAL = new URLSearchParams(location.search).has('local');

const $ = (s, el = document) => el.querySelector(s);
const esc = (s) => String(s).replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
const S = { cluster: LOCAL ? 'localnet' : 'devnet', conn: null, wallet: null, provider: null, reg: null, hook: null, config: null, cfg: null, assets: [], selected: null };

// ------------------------------------------------------------------------------ helpers

const enc = (s) => Buffer.from(s);
const pda = (seeds) => PublicKey.findProgramAddressSync(seeds, REGISTRY_ID)[0];
const configOf = (authority) => pda([enc('config'), authority.toBuffer()]);
const identityOf = (config, wallet) => pda([enc('identity'), config.toBuffer(), wallet.toBuffer()]);
const mintOf = (config, code) => pda([enc('mint'), config.toBuffer(), enc(code)]);
const assetOf = (mint) => pda([enc('asset'), mint.toBuffer()]);
const vaultOf = (config) => pda([enc('rent-vault'), config.toBuffer()]);
const ata22 = (mint, owner) => spl.getAssociatedTokenAddressSync(mint, owner, true, TOKEN_2022_PROGRAM_ID);
const ataClassic = (mint, owner) => spl.getAssociatedTokenAddressSync(mint, owner, true, TOKEN_PROGRAM_ID);
const me = () => S.wallet.publicKey;
const kindName = (k) => Object.keys(k)[0];

function link(kind, value, text) {
  const v = value.toString();
  const t = text ?? `${v.slice(0, 4)}…${v.slice(-4)}`;
  return `<a href="${CLUSTERS[S.cluster].explorer(kind, v)}" target="_blank" rel="noopener" title="${v}">${esc(t)}</a>`;
}
function log(html, cls = '') {
  const li = document.createElement('li');
  li.className = cls;
  li.innerHTML = html;
  $('#sol-log').prepend(li);
}
function errText(e) {
  const logs = e?.logs ?? e?.transactionLogs ?? e?.simulationResponse?.logs;
  const anchorMsg = e?.error?.errorMessage ?? e?.errorLogs?.join(' ');
  if (anchorMsg) return anchorMsg;
  const hookLine = logs?.find((l) => /Error Message|custom program error|failed/.test(l));
  return hookLine ?? (e?.message || e?.name || String(e));
}
const pk = (s, what = 'address') => { try { return new PublicKey(s.trim()); } catch { throw new Error(`Invalid ${what}: ${s}`); } };
const amountBN = (s, decimals) => {
  if (!/^\d+(\.\d+)?$/.test(s)) throw new Error(`Not a number: ${s}`);
  const [w, f = ''] = s.split('.');
  if (f.length > decimals) throw new Error(`At most ${decimals} decimals`);
  return new BN(w + f.padEnd(decimals, '0'));
};
const fmt = (raw, decimals) => {
  const s = raw.toString().padStart(decimals + 1, '0');
  const w = s.slice(0, s.length - decimals);
  const f = decimals ? s.slice(-decimals).replace(/0+$/, '') : '';
  return Number(w).toLocaleString() + (f ? `.${f}` : '');
};

async function sendIxs(ixs, label, signers = []) {
  const tx = new Transaction().add(...ixs);
  const sig = await S.provider.sendAndConfirm(tx, signers, { commitment: 'confirmed' });
  log(`✅ ${esc(label)}: ${link('tx', sig)}`, 'ok');
  return sig;
}

/** Sign several transactions with one wallet prompt, then send them in order. */
async function sendMany(txIxs, label) {
  const { blockhash, lastValidBlockHeight } = await S.conn.getLatestBlockhash('confirmed');
  const txs = txIxs.map((ixs) => {
    const t = new Transaction().add(...ixs);
    t.feePayer = me();
    t.recentBlockhash = blockhash;
    return t;
  });
  const signed = await S.wallet.signAllTransactions(txs);
  for (const [i, t] of signed.entries()) {
    const sig = await S.conn.sendRawTransaction(t.serialize());
    await S.conn.confirmTransaction({ signature: sig, blockhash, lastValidBlockHeight }, 'confirmed');
    log(`✅ ${esc(label)} ${i + 1}/${signed.length}: ${link('tx', sig)}`, 'ok');
  }
}

function action(btn, fn) {
  btn.onclick = async () => {
    if (!S.wallet) return log('Connect first.', 'err');
    btn.disabled = true;
    try { await fn(); } catch (e) { log(`❌ ${esc(errText(e))}`, 'err'); console.error(e); }
    finally { btn.disabled = false; render(); }
  };
}

function values(container) {
  const v = {};
  container.querySelectorAll('[data-k]').forEach((i) => { v[i.dataset.k] = i.value.trim(); });
  return v;
}

// ------------------------------------------------------------------------------ wallet

function burner() {
  const key = `rwa-studio:sol:burner:${S.cluster}`;
  let secret = localStorage.getItem(key);
  if (!secret) {
    secret = JSON.stringify([...Keypair.generate().secretKey]);
    localStorage.setItem(key, secret);
  }
  const kp = Keypair.fromSecretKey(Uint8Array.from(JSON.parse(secret)));
  return {
    publicKey: kp.publicKey,
    label: 'Burner (this browser)',
    signTransaction: async (t) => { t.partialSign(kp); return t; },
    signAllTransactions: async (ts) => ts.map((t) => { t.partialSign(kp); return t; }),
  };
}

function injected() {
  const list = [];
  const p = window.phantom?.solana ?? (window.solana?.isPhantom ? window.solana : null);
  if (p) list.push(['Phantom', p]);
  if (window.solflare?.isSolflare) list.push(['Solflare', window.solflare]);
  if (window.backpack?.isBackpack) list.push(['Backpack', window.backpack]);
  return list;
}

async function connectInjected(name, p) {
  await p.connect();
  return {
    publicKey: p.publicKey,
    label: name,
    signTransaction: (t) => p.signTransaction(t),
    signAllTransactions: (ts) => p.signAllTransactions(ts),
  };
}

async function connect(walletPromise) {
  S.conn = new Connection(CLUSTERS[S.cluster].url, 'confirmed');
  S.wallet = await walletPromise;
  S.provider = new anchor.AnchorProvider(S.conn, S.wallet, { commitment: 'confirmed' });
  S.reg = new anchor.Program(REGISTRY_IDL, S.provider);
  S.hook = new anchor.Program(HOOK_IDL, S.provider);
  S.config = configOf(me());
  const prog = await S.conn.getAccountInfo(REGISTRY_ID);
  if (!prog?.executable) {
    log(`⚠️ rwa_registry (${REGISTRY_ID.toBase58().slice(0, 8)}…) is not deployed on ${CLUSTERS[S.cluster].name}. See the README to deploy it.`, 'err');
  }
  log(`Connected ${link('address', me())} (${esc(S.wallet.label)}) on ${CLUSTERS[S.cluster].name}`);
  await render();
}

// ------------------------------------------------------------------------------ issuer setup

async function createUsdc() {
  const mint = Keypair.generate();
  const lamports = await spl.getMinimumBalanceForRentExemptMint(S.conn);
  const myAta = ataClassic(mint.publicKey, me());
  await sendIxs([
    web3.SystemProgram.createAccount({ fromPubkey: me(), newAccountPubkey: mint.publicKey, space: spl.MINT_SIZE, lamports, programId: TOKEN_PROGRAM_ID }),
    spl.createInitializeMint2Instruction(mint.publicKey, 6, me(), null, TOKEN_PROGRAM_ID),
    spl.createAssociatedTokenAccountIdempotentInstruction(me(), myAta, me(), mint.publicKey, TOKEN_PROGRAM_ID),
    spl.createMintToInstruction(mint.publicKey, myAta, me(), 10_000e6, [], TOKEN_PROGRAM_ID),
  ], 'Create tUSDC and mint 10,000', [mint]);
  localStorage.setItem(`rwa-studio:sol:usdc:${S.cluster}:${me()}`, mint.publicKey.toBase58());
}

async function initRegistry() {
  const usdc = localStorage.getItem(`rwa-studio:sol:usdc:${S.cluster}:${me()}`);
  if (!usdc) throw new Error('Create tUSDC first: it is the rent currency.');
  const ix1 = await S.reg.methods.initialize().accountsPartial({
    authority: me(), config: S.config, rentMint: new PublicKey(usdc), rentVault: vaultOf(S.config), rentTokenProgram: TOKEN_PROGRAM_ID,
  }).instruction();
  const ix2 = await S.reg.methods.registerInvestor(me(), 356).accountsPartial({ authority: me(), config: S.config }).instruction();
  await sendIxs([ix1, ix2], 'Initialize my registry + verify me');
}

async function faucetSol() {
  const sig = await S.conn.requestAirdrop(me(), 2 * LAMPORTS_PER_SOL);
  await S.conn.confirmTransaction(sig, 'confirmed');
  log(`✅ Airdropped 2 SOL ${link('tx', sig)}`, 'ok');
}

// ------------------------------------------------------------------------------ create assets

const CREATE_FIELDS = {
  stock: [['code', 'Symbol (mint seed, max 16)', 'tAAPL'], ['supply', 'Shares to issue', '1000'], ['max', 'Max supply (shares)', '1000000'], ['to', 'Issue to (verified)', '']],
  land: [['code', 'Parcel code', 'LAND-L1'], ['sqft', 'Area (sqft)', '100'], ['mode', 'nft = one title, sqft = 1 token per sqft', 'sqft'], ['to', 'Issue to (verified)', '']],
  building: [['building', 'Building number (1-99)', '1'], ['flats', 'Number of flats (1-12 per click)', '4'], ['rent', 'Monthly rent per flat (tUSDC)', '400'], ['to', 'Issue flats to (verified)', '']],
};

function renderCreate() {
  const kind = $('#s-kind').value;
  $('#s-fields').innerHTML = CREATE_FIELDS[kind].map(([k, l, d]) =>
    `<label>${esc(l)}<input data-k="${k}" value="${esc(k === 'to' && S.wallet ? me().toBase58() : d)}"></label>`).join('');
}

async function createIxs({ kind, code, decimals, maxSupply, sqft = 0, building = 0, flat = 0, rent = 0, issue, to }) {
  const mint = mintOf(S.config, code);
  const args = { kind: { [kind]: {} }, code, decimals, maxSupply: new BN(maxSupply), sqft, building, flat, monthlyRent: new BN(rent) };
  return [
    await S.reg.methods.createAsset(args).accountsPartial({ authority: me(), config: S.config, mint, tokenProgram: TOKEN_2022_PROGRAM_ID }).instruction(),
    await S.hook.methods.initializeExtraAccountMetaList().accountsPartial({ payer: me(), mint }).instruction(),
    await S.reg.methods.issue(issue).accountsPartial({ authority: me(), config: S.config, mint, recipient: to, tokenProgram: TOKEN_2022_PROGRAM_ID }).instruction(),
  ];
}

async function createAsset() {
  const kind = $('#s-kind').value;
  const v = values($('#s-fields'));
  const to = pk(v.to, 'recipient');
  if (!(await S.reg.account.identity.fetchNullable(identityOf(S.config, to)))?.verified) throw new Error('Recipient is not verified in your registry. Register them under Investors first.');
  if (kind === 'stock') {
    if (v.code.length > 16) throw new Error('Symbol max 16 characters');
    await sendIxs(await createIxs({ kind: 'stock', code: v.code, decimals: 6, maxSupply: amountBN(v.max, 6), issue: amountBN(v.supply, 6), to }), `Create ${v.code} and issue ${v.supply}`);
  } else if (kind === 'land') {
    const sqft = Number(v.sqft);
    const max = v.mode === 'nft' ? 1 : sqft;
    await sendIxs(await createIxs({ kind: 'land', code: v.code, decimals: 0, maxSupply: max, sqft, issue: new BN(max), to }), `Create ${v.code} (${v.mode === 'nft' ? 'title NFT' : `${sqft} sqft tokens`})`);
  } else {
    const b = Number(v.building);
    const n = Number(v.flats);
    if (!(b >= 1 && b <= 99 && n >= 1 && n <= 12)) throw new Error('Building 1-99, flats 1-12 per click');
    const rent = amountBN(v.rent, 6);
    const txs = [];
    for (let f = 1; f <= n; f++) {
      const code = `B${b}-F${String(f).padStart(2, '0')}`;
      txs.push(await createIxs({ kind: 'flat', code, decimals: 0, maxSupply: 1, building: b, flat: f, rent, issue: new BN(1), to }));
    }
    await sendMany(txs, `Create building ${b} flat`);
  }
}

// ------------------------------------------------------------------------------ manage

async function loadAssets() {
  const list = await S.reg.account.asset.all([{ memcmp: { offset: 8, bytes: S.config.toBase58() } }]);
  S.assets = list.map(({ publicKey, account }) => ({ pubkey: publicKey, ...account })).sort((a, b) => a.code.localeCompare(b.code));
}

async function holderBalance(mint, owner) {
  try {
    const acc = await spl.getAccount(S.conn, ata22(mint, owner), 'confirmed', TOKEN_2022_PROGRAM_ID);
    return acc;
  } catch { return null; }
}

async function hookTransferIx(mint, fromOwner, to, amount, decimals) {
  return spl.createTransferCheckedWithTransferHookInstruction(
    S.conn, ata22(mint, fromOwner), mint, ata22(mint, to), fromOwner, BigInt(amount.toString()), decimals, [], 'confirmed', TOKEN_2022_PROGRAM_ID);
}

function assetActions(a) {
  const mint = a.mint;
  const decimals = kindName(a.kind) === 'stock' ? 6 : 0;
  // The hook's extra accounts are derived from the destination account's data, so the client
  // must be able to read it while building the transfer: create it in its own transaction first.
  const ensureDest = async (to) => {
    if (await S.conn.getAccountInfo(ata22(mint, to))) return;
    await sendIxs([spl.createAssociatedTokenAccountIdempotentInstruction(me(), ata22(mint, to), to, mint, TOKEN_2022_PROGRAM_ID)], 'Create recipient token account');
  };
  const acts = [
    { label: 'Transfer (runs the KYC hook)', fields: [['to', 'To wallet'], ['amount', 'Amount', decimals ? '10' : '1']], run: async (v) => {
      const to = pk(v.to);
      await ensureDest(to);
      await sendIxs([await hookTransferIx(mint, me(), to, amountBN(v.amount, decimals), decimals)], `Transfer ${v.amount} ${a.code}`);
    } },
    { label: 'Issue more', fields: [['to', 'To (verified)'], ['amount', 'Amount', '1']], run: async (v) => sendIxs([await S.reg.methods.issue(amountBN(v.amount, decimals)).accountsPartial({ authority: me(), config: S.config, mint, recipient: pk(v.to), tokenProgram: TOKEN_2022_PROGRAM_ID }).instruction()], `Issue ${v.amount} ${a.code}`) },
    { label: 'Freeze / thaw holder', fields: [['who', 'Holder wallet'], ['frozen', 'Frozen (true/false)', 'true']], run: async (v) => sendIxs([await S.reg.methods.setFrozen(v.frozen === 'true').accountsPartial({ authority: me(), config: S.config, mint, holderToken: ata22(mint, pk(v.who)), tokenProgram: TOKEN_2022_PROGRAM_ID }).instruction()], `Set frozen=${v.frozen}`) },
    { label: 'Forced transfer (permanent delegate)', fields: [['from', 'From wallet'], ['to', 'To wallet (verified)'], ['amount', 'Amount', '1']], run: async (v) => {
      const from = pk(v.from);
      const to = pk(v.to);
      const amt = amountBN(v.amount, decimals);
      await ensureDest(to);
      const probe = spl.createTransferCheckedInstruction(ata22(mint, from), mint, ata22(mint, to), S.config, BigInt(amt.toString()), decimals, [], TOKEN_2022_PROGRAM_ID);
      await spl.addExtraAccountMetasForExecute(S.conn, probe, HOOK_ID, ata22(mint, from), mint, ata22(mint, to), S.config, BigInt(amt.toString()), 'confirmed');
      const remaining = probe.keys.slice(4).map((k) => ({ ...k, isSigner: false }));
      const ix = await S.reg.methods.forcedTransfer(amt).accountsPartial({ authority: me(), config: S.config, mint, fromToken: ata22(mint, from), toToken: ata22(mint, to), tokenProgram: TOKEN_2022_PROGRAM_ID }).remainingAccounts(remaining).instruction();
      await sendIxs([ix], `Forced transfer of ${v.amount} ${a.code}`);
    } },
  ];
  if (kindName(a.kind) === 'flat') {
    const rentAccts = (payerOrHolder) => ({ config: S.config, asset: a.pubkey, rentMint: S.cfg.rentMint, rentVault: S.cfg.rentVault, rentTokenProgram: TOKEN_PROGRAM_ID, ...payerOrHolder });
    acts.push(
      { label: 'Pay rent', fields: [['amount', 'tUSDC', fmt(a.monthlyRent, 6).replace(/,/g, '')]], run: async (v) => sendIxs([await S.reg.methods.payRent(amountBN(v.amount, 6)).accountsPartial(rentAccts({ payer: me(), payerRentToken: ataClassic(S.cfg.rentMint, me()) })).instruction()], `Pay ${v.amount} tUSDC rent for ${a.code}`) },
      { label: 'Claim rent (flat owner)', fields: [], run: async () => {
        const mine = ataClassic(S.cfg.rentMint, me());
        await sendIxs([
          spl.createAssociatedTokenAccountIdempotentInstruction(me(), mine, me(), S.cfg.rentMint, TOKEN_PROGRAM_ID),
          await S.reg.methods.claimRent().accountsPartial(rentAccts({ holder: me(), holderFlatToken: ata22(mint, me()), holderRentToken: mine })).instruction(),
        ], `Claim rent for ${a.code}`);
      } },
    );
  }
  return acts;
}

function renderActions(container, list) {
  container.innerHTML = '';
  for (const act of list) {
    const box = document.createElement('details');
    box.className = 'act';
    box.innerHTML = `<summary>${esc(act.label)}</summary><div class="act-body">${act.fields.map(([k, l, d = '']) =>
      `<label>${esc(l)}<input data-k="${k}" value="${esc(d)}"></label>`).join('')}<button class="btn primary">Run</button></div>`;
    action($('button', box), () => act.run(values(box)));
    container.appendChild(box);
  }
}

function investorActions() {
  return [
    { label: 'Register investor (KYC)', fields: [['who', 'Wallet'], ['country', 'Country code', '356']], run: async (v) => sendIxs([await S.reg.methods.registerInvestor(pk(v.who), Number(v.country)).accountsPartial({ authority: me(), config: S.config }).instruction()], 'Register investor') },
    { label: 'Block / unblock', fields: [['who', 'Wallet'], ['blocked', 'Blocked (true/false)', 'true']], run: async (v) => sendIxs([await S.reg.methods.setBlocked(v.blocked === 'true').accountsPartial({ authority: me(), config: S.config, identity: identityOf(S.config, pk(v.who)) }).instruction()], `Set blocked=${v.blocked}`) },
    { label: 'Check wallet', fields: [['who', 'Wallet']], run: async (v) => {
      const id = await S.reg.account.identity.fetchNullable(identityOf(S.config, pk(v.who)));
      log(id ? `verified: <b>${id.verified}</b>, blocked: <b>${id.blocked}</b>, country ${id.country}` : 'Not registered with your registry.');
    } },
  ];
}

// ------------------------------------------------------------------------------ render

async function render() {
  if (!S.wallet) return;
  const sol = await S.conn.getBalance(me()).catch(() => 0);
  $('#s-account').innerHTML = `${link('address', me())} · ${(sol / LAMPORTS_PER_SOL).toFixed(3)} SOL · ${CLUSTERS[S.cluster].name}`;
  S.cfg = await S.reg.account.config.fetchNullable(S.config).catch(() => null);
  const usdc = localStorage.getItem(`rwa-studio:sol:usdc:${S.cluster}:${me()}`);
  let usdcBal = '';
  if (usdc) {
    const bal = await S.conn.getTokenAccountBalance(ataClassic(new PublicKey(usdc), me())).catch(() => null);
    usdcBal = bal ? ` · balance ${bal.value.uiAmountString}` : '';
  }
  $('#s-usdc').innerHTML = usdc ? `${link('address', usdc)}${usdcBal}` : '<span class="muted">not created</span>';
  $('#s-config').innerHTML = S.cfg ? `${link('address', S.config)} <span class="muted">rent in ${link('address', S.cfg.rentMint)}</span>` : '<span class="muted">not initialized</span>';
  renderActions($('#s-investors'), investorActions());
  renderCreate();
  if (!S.cfg) { $('#s-assets').innerHTML = '<p class="muted">Initialize your registry first.</p>'; $('#s-manage').hidden = true; return; }

  await loadAssets();
  const list = $('#s-assets');
  list.innerHTML = S.assets.length ? '' : '<p class="muted">No assets yet.</p>';
  for (const a of S.assets) {
    const b = document.createElement('button');
    const key = a.mint.toBase58();
    b.className = `asset-chip${key === S.selected ? ' on' : ''}`;
    b.innerHTML = `<b>${esc(a.code)}</b><span>${esc(kindName(a.kind))}${kindName(a.kind) === 'flat' ? ` · bldg ${a.building}` : ''}</span>`;
    b.onclick = () => { S.selected = key; render(); };
    list.appendChild(b);
  }
  const a = S.assets.find((x) => x.mint.toBase58() === S.selected);
  $('#s-manage').hidden = !a;
  if (!a) return;
  const decimals = kindName(a.kind) === 'stock' ? 6 : 0;
  const [mintInfo, mine] = await Promise.all([spl.getMint(S.conn, a.mint, 'confirmed', TOKEN_2022_PROGRAM_ID), holderBalance(a.mint, me())]);
  const facts = [
    ['Mint (Token-2022)', link('address', a.mint)],
    ['Kind', kindName(a.kind)],
    ['Supply / max', `${fmt(mintInfo.supply, decimals)} / ${fmt(a.maxSupply, decimals)}`],
    ['My balance', mine ? `${fmt(mine.amount, decimals)}${mine.isFrozen ? ' (frozen)' : ''}` : '0'],
  ];
  if (kindName(a.kind) === 'land') facts.push(['Area', `${a.sqft} sqft`]);
  if (kindName(a.kind) === 'flat') facts.push(['Building / flat', `${a.building} / ${a.flat}`], ['Monthly rent', `${fmt(a.monthlyRent, 6)} tUSDC`], ['Unclaimed rent', `${fmt(a.rentUnclaimed, 6)} tUSDC`], ['Rent paid in total', `${fmt(a.rentPaidTotal, 6)} tUSDC`]);
  $('#s-title').textContent = a.code;
  $('#s-facts').innerHTML = facts.map(([k, v]) => `<dt>${esc(k)}</dt><dd>${v}</dd>`).join('');
  renderActions($('#s-actions'), assetActions(a));
}

function mount() {
  const root = $('#sol-studio');
  if (!root) return;
  root.innerHTML = `
    <div class="card">
      <div class="step"><span class="n">1</span><b>Connect</b></div>
      <div class="row">
        <label style="flex-direction:row;align-items:center;gap:6px">Cluster <select id="s-cluster"><option value="devnet">Devnet</option><option value="localnet">Localnet (127.0.0.1:8899)</option></select></label>
        <span id="s-wallets" class="row"></span>
        <button class="btn" id="s-burner">Use burner wallet</button>
        <button class="btn" id="s-airdrop">Airdrop 2 SOL</button>
      </div>
      <p id="s-account" class="muted" style="margin:8px 0 0">Not connected</p>
      <p class="warn-note" style="margin:6px 0 0">The burner key lives in this browser's storage: use it only on devnet or localnet.</p>
    </div>
    <div class="card">
      <div class="step"><span class="n">2</span><b>Become an issuer</b> <span class="muted">(your own config PDA, KYC list and assets)</span></div>
      <table>
        <tr><td>Rent currency (classic SPL, you are mint authority)</td><td id="s-usdc">–</td><td><button class="btn" id="s-usdc-btn">Create tUSDC + mint 10,000</button></td></tr>
        <tr><td>My registry config</td><td id="s-config">–</td><td><button class="btn" id="s-init">Initialize + verify me</button></td></tr>
      </table>
      <details style="margin-top:10px"><summary><b>Investors</b>: KYC, block, check</summary><div id="s-investors"></div></details>
    </div>
    <div class="card">
      <div class="step"><span class="n">3</span><b>Create a Token-2022 asset</b> <span class="muted">(transfer hook + permanent delegate + freeze)</span></div>
      <div class="form"><label>Asset type<select id="s-kind"><option value="stock">Stock</option><option value="land">Land</option><option value="building">Storage building (one NFT per flat)</option></select></label></div>
      <div class="form" id="s-fields"></div>
      <button class="btn primary" id="s-create">Create asset</button>
    </div>
    <div class="card">
      <div class="step"><span class="n">4</span><b>My assets</b> <span class="muted">(read from chain)</span></div>
      <div class="assets" id="s-assets"></div>
      <div id="s-manage" hidden style="margin-top:14px">
        <h3 id="s-title" style="text-transform:none;letter-spacing:0;color:var(--ink);font-size:16px"></h3>
        <dl class="facts" id="s-facts"></dl>
        <div id="s-actions" style="margin-top:12px"></div>
      </div>
    </div>
    <div class="card"><b>Activity</b><ul class="log" id="sol-log"></ul></div>`;

  $('#s-cluster').value = S.cluster;
  $('#s-cluster').onchange = () => { S.cluster = $('#s-cluster').value; S.wallet = null; $('#s-account').textContent = 'Not connected'; };
  const box = $('#s-wallets');
  for (const [name, p] of injected()) {
    const b = document.createElement('button');
    b.className = 'btn primary';
    b.textContent = `Connect ${name}`;
    b.onclick = () => connect(connectInjected(name, p)).catch((e) => log(`❌ ${esc(errText(e))}`, 'err'));
    box.appendChild(b);
  }
  $('#s-burner').onclick = () => connect(Promise.resolve(burner())).catch((e) => log(`❌ ${esc(errText(e))}`, 'err'));
  action($('#s-airdrop'), faucetSol);
  action($('#s-usdc-btn'), createUsdc);
  action($('#s-init'), initRegistry);
  action($('#s-create'), createAsset);
  $('#s-kind').onchange = renderCreate;
  renderCreate();
}

mount();
