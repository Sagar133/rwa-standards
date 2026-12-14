import * as anchor from "@coral-xyz/anchor";
import { Program, BN } from "@coral-xyz/anchor";
import {
  Keypair,
  PublicKey,
  SystemProgram,
  Transaction,
  sendAndConfirmTransaction,
} from "@solana/web3.js";
import {
  TOKEN_2022_PROGRAM_ID,
  TOKEN_PROGRAM_ID,
  ASSOCIATED_TOKEN_PROGRAM_ID,
  createMint,
  createAccount,
  mintTo,
  getAccount,
  getAssociatedTokenAddressSync,
  createAssociatedTokenAccountIdempotent,
  createTransferCheckedWithTransferHookInstruction,
  addExtraAccountMetasForExecute,
  createTransferCheckedInstruction,
} from "@solana/spl-token";
import { expect } from "chai";
import { RwaRegistry } from "../target/types/rwa_registry";
import { RwaTransferHook } from "../target/types/rwa_transfer_hook";

const INDIA = 356;
const USA = 840;

describe("RWA on Solana: Token-2022 + transfer hook + rent", () => {
  const provider = anchor.AnchorProvider.env();
  anchor.setProvider(provider);
  const conn = provider.connection;
  const issuer = (provider.wallet as anchor.Wallet).payer;

  const registry = anchor.workspace.RwaRegistry as Program<RwaRegistry>;
  const hook = anchor.workspace.RwaTransferHook as Program<RwaTransferHook>;

  const alice = Keypair.generate();
  const bob = Keypair.generate();
  const carol = Keypair.generate(); // never verified
  const tenant = Keypair.generate();

  const pda = (seeds: (Buffer | Uint8Array)[], program = registry.programId) =>
    PublicKey.findProgramAddressSync(seeds, program)[0];
  const config = pda([Buffer.from("config"), issuer.publicKey.toBuffer()]);
  const identity = (w: PublicKey) => pda([Buffer.from("identity"), config.toBuffer(), w.toBuffer()]);
  const mintFor = (code: string) => pda([Buffer.from("mint"), config.toBuffer(), Buffer.from(code)]);
  const rentVault = pda([Buffer.from("rent-vault"), config.toBuffer()]);
  const assetFor = (mint: PublicKey) => pda([Buffer.from("asset"), mint.toBuffer()]);
  const ata = (mint: PublicKey, owner: PublicKey) =>
    getAssociatedTokenAddressSync(mint, owner, false, TOKEN_2022_PROGRAM_ID);

  let usdc: PublicKey;

  async function createAsset(code: string, kind: object, decimals: number, maxSupply: number, extra: Partial<{ sqft: number; building: number; flat: number; rent: number }> = {}) {
    const mint = mintFor(code);
    await registry.methods
      .createAsset({
        kind: kind as any,
        code,
        decimals,
        maxSupply: new BN(maxSupply),
        sqft: extra.sqft ?? 0,
        building: extra.building ?? 0,
        flat: extra.flat ?? 0,
        monthlyRent: new BN(extra.rent ?? 0),
      })
      .accountsPartial({ authority: issuer.publicKey, config, mint, tokenProgram: TOKEN_2022_PROGRAM_ID })
      .rpc();
    await hook.methods.initializeExtraAccountMetaList().accountsPartial({ payer: issuer.publicKey, mint }).rpc();
    return mint;
  }

  async function issue(mint: PublicKey, to: PublicKey, amount: number) {
    await registry.methods
      .issue(new BN(amount))
      .accountsPartial({
        authority: issuer.publicKey,
        mint,
        recipient: to,
        tokenProgram: TOKEN_2022_PROGRAM_ID,
      })
      .rpc();
  }

  async function transfer(mint: PublicKey, from: Keypair, to: PublicKey, amount: number, decimals: number) {
    await createAssociatedTokenAccountIdempotent(conn, issuer, mint, to, {}, TOKEN_2022_PROGRAM_ID);
    const ix = await createTransferCheckedWithTransferHookInstruction(
      conn, ata(mint, from.publicKey), mint, ata(mint, to), from.publicKey,
      BigInt(amount), decimals, [], "confirmed", TOKEN_2022_PROGRAM_ID,
    );
    await sendAndConfirmTransaction(conn, new Transaction().add(ix), [issuer, from]);
  }

  before(async () => {
    for (const k of [alice, bob, carol, tenant]) {
      const sig = await conn.requestAirdrop(k.publicKey, 2e9);
      await conn.confirmTransaction(sig);
    }
    usdc = await createMint(conn, issuer, issuer.publicKey, null, 6, undefined, undefined, TOKEN_PROGRAM_ID);
    await registry.methods
      .initialize()
      .accountsPartial({ authority: issuer.publicKey, rentMint: usdc, rentVault, rentTokenProgram: TOKEN_PROGRAM_ID })
      .rpc();
    for (const [w, c] of [[alice.publicKey, INDIA], [bob.publicKey, USA]] as const) {
      await registry.methods.registerInvestor(w, c).accountsPartial({ authority: issuer.publicKey }).rpc();
    }
  });

  it("stocks: KYC'd holders can trade, unverified wallets cannot receive", async () => {
    const mint = await createAsset("tAAPL", { stock: {} }, 6, 1_000_000e6);
    await issue(mint, alice.publicKey, 1_000e6);
    await transfer(mint, alice, bob.publicKey, 10e6, 6);
    expect(Number((await getAccount(conn, ata(mint, bob.publicKey), undefined, TOKEN_2022_PROGRAM_ID)).amount)).to.eq(10e6);

    let failed = false;
    try {
      await transfer(mint, alice, carol.publicKey, 1e6, 6);
    } catch (e) {
      failed = true;
      expect(String(e)).to.match(/ReceiverNotVerified|0x1771|custom program error/);
    }
    expect(failed).to.eq(true);
  });

  it("land: 100 sqft fractionalised by sqft, capped at 100", async () => {
    const mint = await createAsset("LAND-L1", { land: {} }, 0, 100, { sqft: 100 });
    await issue(mint, alice.publicKey, 100);
    let failed = false;
    try {
      await issue(mint, alice.publicKey, 1);
    } catch {
      failed = true;
    }
    expect(failed).to.eq(true);
    await transfer(mint, alice, bob.publicKey, 25, 0);
  });

  it("enforcement: freeze, then forced transfer with the permanent delegate", async () => {
    const mint = mintFor("tAAPL");
    await registry.methods
      .setFrozen(true)
      .accountsPartial({ authority: issuer.publicKey, mint, holderToken: ata(mint, bob.publicKey), tokenProgram: TOKEN_2022_PROGRAM_ID })
      .rpc();

    // Resolve the hook's extra accounts exactly as Token-2022 will.
    const probe = createTransferCheckedInstruction(
      ata(mint, bob.publicKey), mint, ata(mint, alice.publicKey), config, 5e6, 6, [], TOKEN_2022_PROGRAM_ID,
    );
    await addExtraAccountMetasForExecute(
      conn, probe, hook.programId, ata(mint, bob.publicKey), mint, ata(mint, alice.publicKey), config, 5e6, "confirmed",
    );
    const remaining = probe.keys.slice(4).map((k) => ({ ...k, isSigner: false }));

    await registry.methods
      .forcedTransfer(new BN(5e6))
      .accountsPartial({
        authority: issuer.publicKey,
        mint,
        fromToken: ata(mint, bob.publicKey),
        toToken: ata(mint, alice.publicKey),
        tokenProgram: TOKEN_2022_PROGRAM_ID,
      })
      .remainingAccounts(remaining)
      .rpc();
    expect(Number((await getAccount(conn, ata(mint, bob.publicKey), undefined, TOKEN_2022_PROGRAM_ID)).amount)).to.eq(5e6);
  });

  it("flats: rent paid for flat B2-F03 is claimed by its owner", async () => {
    const mint = await createAsset("B2-F03", { flat: {} }, 0, 1, { building: 2, flat: 3, rent: 450e6 });
    await issue(mint, alice.publicKey, 1);
    await transfer(mint, alice, bob.publicKey, 1, 0);

    const tenantUsdc = await createAccount(conn, issuer, usdc, tenant.publicKey, undefined, undefined, TOKEN_PROGRAM_ID);
    await mintTo(conn, issuer, usdc, tenantUsdc, issuer, 450e6, [], undefined, TOKEN_PROGRAM_ID);
    await registry.methods
      .payRent(new BN(450e6))
      .accountsPartial({
        payer: tenant.publicKey,
        config,
        asset: assetFor(mint),
        rentMint: usdc,
        payerRentToken: tenantUsdc,
        rentVault,
        rentTokenProgram: TOKEN_PROGRAM_ID,
      })
      .signers([tenant])
      .rpc();

    const bobUsdc = await createAccount(conn, issuer, usdc, bob.publicKey, undefined, undefined, TOKEN_PROGRAM_ID);
    await registry.methods
      .claimRent()
      .accountsPartial({
        holder: bob.publicKey,
        config,
        asset: assetFor(mint),
        holderFlatToken: ata(mint, bob.publicKey),
        rentMint: usdc,
        holderRentToken: bobUsdc,
        rentVault,
        rentTokenProgram: TOKEN_PROGRAM_ID,
      })
      .signers([bob])
      .rpc();
    expect(Number((await getAccount(conn, bobUsdc)).amount)).to.eq(450e6);
  });

  it("multi-issuer: a second issuer gets its own registry, investors and tAAPL", async () => {
    const issuer2 = Keypair.generate();
    await conn.confirmTransaction(await conn.requestAirdrop(issuer2.publicKey, 5e9));
    const config2 = pda([Buffer.from("config"), issuer2.publicKey.toBuffer()]);
    const mint2 = pda([Buffer.from("mint"), config2.toBuffer(), Buffer.from("tAAPL")]);
    await registry.methods
      .initialize()
      .accountsPartial({ authority: issuer2.publicKey, rentMint: usdc, rentTokenProgram: TOKEN_PROGRAM_ID })
      .signers([issuer2])
      .rpc();
    await registry.methods
      .createAsset({ kind: { stock: {} } as any, code: "tAAPL", decimals: 6, maxSupply: new BN(1e12), sqft: 0, building: 0, flat: 0, monthlyRent: new BN(0) })
      .accountsPartial({ authority: issuer2.publicKey, config: config2, mint: mint2, tokenProgram: TOKEN_2022_PROGRAM_ID })
      .signers([issuer2])
      .rpc();
    expect(mint2.equals(mintFor("tAAPL"))).to.eq(false);

    // alice is verified with issuer 1 only, so issuer 2 cannot issue to her yet.
    let failed = false;
    try {
      await registry.methods
        .issue(new BN(1e6))
        .accountsPartial({ authority: issuer2.publicKey, config: config2, mint: mint2, recipient: alice.publicKey, tokenProgram: TOKEN_2022_PROGRAM_ID })
        .signers([issuer2])
        .rpc();
    } catch {
      failed = true;
    }
    expect(failed).to.eq(true);
  });
});

