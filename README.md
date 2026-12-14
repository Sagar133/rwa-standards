# rwa-standards

One real-world portfolio tokenized under every major standard, so they can be compared on
working code instead of marketing:

| Asset | Count | Nature |
|---|---|---|
| Listed stocks | 5 (tAAPL, tMSFT, tNVDA, tTSLA, tAMZN, sample tickers) | fungible, fractional, pay dividends |
| Land | 1 plot, 100 sqft | one title; can be split by sqft |
| Storage buildings | 5 buildings, 40 flats (4/6/8/10/12) | each flat is owned; **rent is the yield** (400–600 USDC/month) |

Open **[`docs/index.html`](docs/index.html)** for the tabbed comparison: one tab per standard,
a Solana tab, a verdict, and the **Studio**.

## Studio: deploy and create your own assets

The **Studio ▸ Build** tab is a working issuer console in the browser (no backend):

- **EVM** (any EIP-6963 wallet, testnets only: Sepolia, Base/Arbitrum/OP Sepolia, Amoy):
  deploy an identity registry and a test USDC, then create a stock, a land parcel or a storage
  building under **ERC-7943, ERC-3643, ERC-1400 or ERC-4626 + 7540**. Each asset gets its own
  console: KYC, transfers, freeze, forced transfer, pause, documents, dividends, rent, vault
  deposits and async redemptions. Deployed addresses are kept in the browser's storage.
- **Solana** (Phantom, Solflare, Backpack, or a burner key for devnet/localnet): become an issuer
  on the shared `rwa_registry` program (each wallet gets its own config PDA), create
  Token-2022 stocks, land or a building of flat NFTs, and run transfers through the KYC hook,
  freeze, forced transfer, and rent pay/claim. Assets are read back from chain.

Try it locally against anvil and a test validator with `?local`:

```bash
anvil &                                              # EVM, uses dev account 0
cd solana && solana-test-validator --reset \
  --bpf-program e2RvSkqYoCJSHsog1cec7pSkyVehi8kPmzUuEkjMY62 target/deploy/rwa_registry.so \
  --bpf-program HvWNepyrrjHK5pmWhyeeVTGsVej7EnteNWvM83HVMMHZ target/deploy/rwa_transfer_hook.so &
cd ../docs && python3 -m http.server 8765            # open http://127.0.0.1:8765/?local#studio
```

After changing Solidity, regenerate the browser bytecode with
`cd evm && forge build && node script/export-artifacts.mjs`. After changing a Solana program,
copy `solana/target/idl/*.json` to `docs/solana/`.

```
evm/      Foundry, Solidity 0.8.30, OpenZeppelin 5.4
  src/common/    IdentityRegistry (shared KYC), YieldDistributor (rent/dividends), Assets
  src/erc7943/   uRWA: URWA20 (stocks), URWA721 (land), URWA1155 (flats)
  src/erc3643/   T-REX: T3643Token + ModularCompliance + CountryRestrict / MaxBalance modules
  src/erc1400/   SecurityToken1400: partitions, documents, controller, ERC-1066 codes
  src/erc4626/   BuildingVault: ERC-4626 + ERC-7540 async redemption, rent → share price
  test/          45 tests, incl. fuzz and a like-for-like gas comparison
  script/        export-artifacts.mjs: ABI + bytecode for the Studio
solana/   Anchor 0.31 workspace (Rust)
  programs/rwa_registry/       KYC identities, Token-2022 mint creation, issue, freeze,
                               forced transfer, per-flat rent vault
  programs/rwa_transfer_hook/  Token-2022 transfer hook: both wallets must be verified
  tests/rwa.ts                 end-to-end test against a local validator
docs/     static comparison UI + Studio (no build step)
```

## Run

```bash
cd evm && forge test            # all EVM tests
forge test --mt test_gas -vv    # gas table used in the UI
```

Solana (Rust 1.100, Solana CLI 4.4, Anchor 0.31.1 via `avm`):

```bash
cd solana && pnpm install
anchor build --no-idl -- --tools-version v1.57
anchor idl build -p rwa_registry -o target/idl/rwa_registry.json -t target/types/rwa_registry.ts
anchor idl build -p rwa_transfer_hook -o target/idl/rwa_transfer_hook.json -t target/types/rwa_transfer_hook.ts
anchor test --skip-build
```

A plain `anchor build` picks old platform-tools (v1.46), whose cargo can't parse current
crates, so the build is pinned to v1.57 and the IDLs are built separately. Program ids live in
`target/deploy/*-keypair.json`. After `anchor keys sync`, also update
`TRANSFER_HOOK_PROGRAM_ID` in `rwa_registry/src/lib.rs`: sync doesn't touch it.

## The verdict, in short

| | Stocks | Land | Owned flats + rent | Status | Transfer gas |
|---|---|---|---|---|---|
| **ERC-7943** on 20/721/1155 | ●●●●● | ●●●●● | ●●●●● | Final | 80–87k |
| **ERC-3643** | ●●●●● | ●●●○○ | ●●○○○ | Final | 112k |
| **ERC-1400** | ●●●○○ | ●●○○○ | ●●○○○ | Draft | 174k |
| **ERC-4626 + 7540** | ●○○○○ | ●○○○○ | ●●●●○ pooled | Final | 68k |
| **Solana Token-2022** | ●●●●● | ●●●●○ | ●●●●○ | Production | n/a |

**EVM:** use ERC-7943 everywhere: ERC-20 for stocks, ERC-721 for the land title, ERC-1155
for flats (one id per flat, rent per flat). Pick ERC-3643 for stocks when your transfer agent
or regulator expects T-REX tooling. Wrap the flats in an ERC-4626 + 7540 vault when investors
want pooled building exposure. Don't start new work on ERC-1400.

**Solana:** use Token-2022 for every asset, with one transfer-hook program (KYC on every
transfer, DEX trades included), permanent delegate (court orders, lost keys) and freeze
authority. Add Scaled UI Amount for stock splits and metadata for tickers. Land and flats are
Token-2022 NFTs behind the same hook, so one audited path covers all assets. Use Metaplex Core
if marketplace display matters more. Avoid classic SPL Token and compressed NFTs for regulated
assets.

## Design notes

- **One identity registry for all standards** isolates the comparison to the token layer.
  ERC-3643's ONCHAINID is simplified to it.
- **YieldDistributor** is an O(1) "magnified per-unit" accumulator keyed by token id or
  partition. Holders at payment time keep their share after selling; rounding is always down
  (at most 1 base unit of dust per payment stays in the contract).
- **ERC-7943 forced transfers** run in a single-party permissioned context. They bypass
  `canTransfer`, still require `canReceive`, and unfreeze exactly the frozen amount they move,
  as the spec requires.
- **BuildingVault NAV** = idle cash − cash reserved for fulfilled redemptions + appraised
  property value. Redemptions are priced at fulfilment. Lump-sum rent can be front-run by
  deposits; stream it in production.
- **Solana hook in a separate program.** Solana forbids A → B → A re-entrancy, so the
  registry's `forced_transfer` (registry → Token-2022 → hook) needs the hook to live outside
  the registry.

## Status and caveats

- EVM: all tests pass (`forge test`).
- Solana: both programs build, and `anchor test` passes (5 end-to-end tests on a local
  validator: KYC-gated transfers, land supply cap, freeze + forced transfer through the hook,
  per-flat rent pay and claim, two issuers side by side).
- Solana programs are not yet deployed to devnet, so the Studio's Solana side runs on
  localnet until they are (`anchor deploy --provider.cluster devnet`).
- Anchor 1.x is out. This project stays on 0.31.1; migrating is a separate step.
- Educational code: not audited, simplified identity, sample tickers. Not investment or
  legal advice.
