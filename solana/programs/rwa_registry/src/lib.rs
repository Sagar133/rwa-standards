//! rwa_registry: the issuer's program for tokenized real-world assets on Solana.
//!
//! Every asset (5 stocks, the 100 sqft land plot, 40 flats in 5 storage buildings) is a
//! **Token-2022 mint** created by this program with three extensions:
//!
//! | Extension          | Why                                                          |
//! |--------------------|--------------------------------------------------------------|
//! | TransferHook       | every transfer calls `rwa_transfer_hook`, which requires both |
//! |                    | wallets to hold a verified [`Identity`] here (KYC gate)       |
//! | PermanentDelegate  | the config PDA can move tokens from any account: court       |
//! |                    | orders, lost keys ([`rwa_registry::forced_transfer`])         |
//! | Freeze authority   | the config PDA can freeze a holder (sanctions, disputes)     |
//!
//! Rent for each flat is paid in a stablecoin into a program vault and claimed by whoever
//! holds that flat's NFT (see [`rwa_registry::pay_rent`] / [`rwa_registry::claim_rent`]).
//!
//! Multi-issuer: every authority gets its own [`Config`] PDA `["config", authority]`, and
//! identities, mints and the rent vault are namespaced by that config. Anyone can be an issuer
//! on a shared deployment without touching anyone else's investors or assets.
//!
//! The hook lives in a separate program on purpose: Solana forbids re-entrancy A -> B -> A,
//! so `forced_transfer` (registry -> Token-2022 -> hook) only works if the hook is not the
//! registry itself.

use anchor_lang::prelude::*;
use anchor_lang::solana_program::{instruction::AccountMeta, program::invoke_signed};
use anchor_spl::associated_token::AssociatedToken;
use anchor_spl::token_2022::spl_token_2022;
use anchor_spl::token_interface::{
    self, FreezeAccount, Mint, MintTo, ThawAccount, TokenAccount, TokenInterface, TransferChecked,
};

pub mod state;
pub use state::*;

declare_id!("e2RvSkqYoCJSHsog1cec7pSkyVehi8kPmzUuEkjMY62");

/// The transfer-hook program every asset mint points at (`programs/rwa_transfer_hook`).
pub const TRANSFER_HOOK_PROGRAM_ID: Pubkey =
    anchor_lang::solana_program::pubkey!("HvWNepyrrjHK5pmWhyeeVTGsVej7EnteNWvM83HVMMHZ");

pub const CONFIG_SEED: &[u8] = b"config";
pub const IDENTITY_SEED: &[u8] = b"identity";
pub const ASSET_SEED: &[u8] = b"asset";
pub const MINT_SEED: &[u8] = b"mint";
pub const RENT_VAULT_SEED: &[u8] = b"rent-vault";

#[program]
pub mod rwa_registry {
    use super::*;

    /// One-time setup: the issuer authority and the stablecoin used for rent.
    pub fn initialize(ctx: Context<Initialize>) -> Result<()> {
        let config = &mut ctx.accounts.config;
        config.authority = ctx.accounts.authority.key();
        config.rent_mint = ctx.accounts.rent_mint.key();
        config.rent_vault = ctx.accounts.rent_vault.key();
        config.bump = ctx.bumps.config;
        Ok(())
    }

    // ------------------------------------------------------------------ identity (KYC)

    /// Mark `wallet` as KYC-verified with an ISO-3166 numeric country code.
    pub fn register_investor(ctx: Context<RegisterInvestor>, wallet: Pubkey, country: u16) -> Result<()> {
        let id = &mut ctx.accounts.identity;
        id.wallet = wallet;
        id.country = country;
        id.verified = true;
        id.bump = ctx.bumps.identity;
        emit!(InvestorRegistered { wallet, country });
        Ok(())
    }

    /// Block or unblock a wallet everywhere at once (all assets share this registry).
    pub fn set_blocked(ctx: Context<SetBlocked>, blocked: bool) -> Result<()> {
        ctx.accounts.identity.blocked = blocked;
        emit!(InvestorBlocked { wallet: ctx.accounts.identity.wallet, blocked });
        Ok(())
    }

    // ------------------------------------------------------------------ assets

    /// Create a Token-2022 mint (hook + permanent delegate + freeze) and its [`Asset`] record.
    pub fn create_asset(ctx: Context<CreateAsset>, args: AssetArgs) -> Result<()> {
        args.validate()?;
        let asset = &mut ctx.accounts.asset;
        asset.config = ctx.accounts.config.key();
        asset.kind = args.kind;
        asset.code = args.code;
        asset.mint = ctx.accounts.mint.key();
        asset.max_supply = args.max_supply;
        asset.sqft = args.sqft;
        asset.building = args.building;
        asset.flat = args.flat;
        asset.monthly_rent = args.monthly_rent;
        asset.bump = ctx.bumps.asset;
        emit!(AssetCreated { mint: asset.mint, kind: asset.kind, code: asset.code.clone() });
        Ok(())
    }

    /// Mint to a verified investor, never past the asset's cap (1 for a flat, 100 for land
    /// fractionalised by sqft).
    pub fn issue(ctx: Context<Issue>, amount: u64) -> Result<()> {
        require!(ctx.accounts.recipient_identity.is_allowed(), RwaError::NotVerified);
        let supply = ctx.accounts.mint.supply;
        require!(
            supply.checked_add(amount).ok_or(RwaError::Overflow)? <= ctx.accounts.asset.max_supply,
            RwaError::ExceedsMaxSupply
        );
        let authority = ctx.accounts.config.authority;
        let bump = [ctx.accounts.config.bump];
        let seeds: &[&[&[u8]]] = &[&[CONFIG_SEED, authority.as_ref(), &bump]];
        token_interface::mint_to(
            CpiContext::new_with_signer(
                ctx.accounts.token_program.to_account_info(),
                MintTo {
                    mint: ctx.accounts.mint.to_account_info(),
                    to: ctx.accounts.recipient_token.to_account_info(),
                    authority: ctx.accounts.config.to_account_info(),
                },
                seeds,
            ),
            amount,
        )
    }

    // ------------------------------------------------------------------ enforcement

    /// Freeze or thaw one holder's token account for one asset.
    pub fn set_frozen(ctx: Context<SetFrozen>, frozen: bool) -> Result<()> {
        let authority = ctx.accounts.config.authority;
        let bump = [ctx.accounts.config.bump];
        let seeds: &[&[&[u8]]] = &[&[CONFIG_SEED, authority.as_ref(), &bump]];
        let program = ctx.accounts.token_program.to_account_info();
        if frozen {
            token_interface::freeze_account(CpiContext::new_with_signer(
                program,
                FreezeAccount {
                    account: ctx.accounts.holder_token.to_account_info(),
                    mint: ctx.accounts.mint.to_account_info(),
                    authority: ctx.accounts.config.to_account_info(),
                },
                seeds,
            ))
        } else {
            token_interface::thaw_account(CpiContext::new_with_signer(
                program,
                ThawAccount {
                    account: ctx.accounts.holder_token.to_account_info(),
                    mint: ctx.accounts.mint.to_account_info(),
                    authority: ctx.accounts.config.to_account_info(),
                },
                seeds,
            ))
        }
    }

    /// Court order / lost-key recovery: move tokens with the permanent delegate. Thaws the
    /// source first if needed. The hook still runs and still requires a verified receiver.
    ///
    /// `remaining_accounts` = the hook's extra accounts, in order: extra-account-meta list,
    /// hook program, registry program, source identity, destination identity.
    /// `@solana/spl-token`'s `addExtraAccountMetasForExecute` resolves them client-side.
    pub fn forced_transfer<'info>(
        ctx: Context<'_, '_, 'info, 'info, ForcedTransfer<'info>>,
        amount: u64,
    ) -> Result<()> {
        let authority = ctx.accounts.config.authority;
        let bump = [ctx.accounts.config.bump];
        let seeds: &[&[&[u8]]] = &[&[CONFIG_SEED, authority.as_ref(), &bump]];
        if ctx.accounts.from_token.is_frozen() {
            token_interface::thaw_account(CpiContext::new_with_signer(
                ctx.accounts.token_program.to_account_info(),
                ThawAccount {
                    account: ctx.accounts.from_token.to_account_info(),
                    mint: ctx.accounts.mint.to_account_info(),
                    authority: ctx.accounts.config.to_account_info(),
                },
                seeds,
            ))?;
        }

        // anchor-spl's transfer_checked helper does not forward hook accounts, so build the
        // instruction by hand and append them.
        let mut ix = spl_token_2022::instruction::transfer_checked(
            &ctx.accounts.token_program.key(),
            &ctx.accounts.from_token.key(),
            &ctx.accounts.mint.key(),
            &ctx.accounts.to_token.key(),
            &ctx.accounts.config.key(),
            &[],
            amount,
            ctx.accounts.mint.decimals,
        )?;
        let mut infos = vec![
            ctx.accounts.from_token.to_account_info(),
            ctx.accounts.mint.to_account_info(),
            ctx.accounts.to_token.to_account_info(),
            ctx.accounts.config.to_account_info(),
        ];
        for acc in ctx.remaining_accounts.iter() {
            ix.accounts.push(AccountMeta {
                pubkey: *acc.key,
                is_signer: false,
                is_writable: acc.is_writable,
            });
            infos.push(acc.clone());
        }
        invoke_signed(&ix, &infos, seeds)?;

        emit!(ForcedTransferEvent {
            mint: ctx.accounts.mint.key(),
            from: ctx.accounts.from_token.owner,
            to: ctx.accounts.to_token.owner,
            amount,
        });
        Ok(())
    }

    // ------------------------------------------------------------------ rent (flats)

    /// A tenant pays rent for one flat into the program vault.
    pub fn pay_rent(ctx: Context<PayRent>, amount: u64) -> Result<()> {
        require!(ctx.accounts.asset.kind == AssetKind::Flat, RwaError::NotAFlat);
        token_interface::transfer_checked(
            CpiContext::new(
                ctx.accounts.rent_token_program.to_account_info(),
                TransferChecked {
                    from: ctx.accounts.payer_rent_token.to_account_info(),
                    mint: ctx.accounts.rent_mint.to_account_info(),
                    to: ctx.accounts.rent_vault.to_account_info(),
                    authority: ctx.accounts.payer.to_account_info(),
                },
            ),
            amount,
            ctx.accounts.rent_mint.decimals,
        )?;
        let asset = &mut ctx.accounts.asset;
        asset.rent_unclaimed = asset.rent_unclaimed.checked_add(amount).ok_or(RwaError::Overflow)?;
        asset.rent_paid_total = asset.rent_paid_total.checked_add(amount).ok_or(RwaError::Overflow)?;
        emit!(RentPaid { mint: asset.mint, payer: ctx.accounts.payer.key(), amount });
        Ok(())
    }

    /// The current owner of a flat's NFT collects its unclaimed rent. A seller should claim
    /// before selling; whatever is unclaimed transfers with the flat.
    pub fn claim_rent(ctx: Context<ClaimRent>) -> Result<()> {
        require!(ctx.accounts.holder_identity.is_allowed(), RwaError::NotVerified);
        let amount = ctx.accounts.asset.rent_unclaimed;
        require!(amount > 0, RwaError::NothingToClaim);
        ctx.accounts.asset.rent_unclaimed = 0;

        let authority = ctx.accounts.config.authority;
        let bump = [ctx.accounts.config.bump];
        let seeds: &[&[&[u8]]] = &[&[CONFIG_SEED, authority.as_ref(), &bump]];
        token_interface::transfer_checked(
            CpiContext::new_with_signer(
                ctx.accounts.rent_token_program.to_account_info(),
                TransferChecked {
                    from: ctx.accounts.rent_vault.to_account_info(),
                    mint: ctx.accounts.rent_mint.to_account_info(),
                    to: ctx.accounts.holder_rent_token.to_account_info(),
                    authority: ctx.accounts.config.to_account_info(),
                },
                seeds,
            ),
            amount,
            ctx.accounts.rent_mint.decimals,
        )?;
        emit!(RentClaimed { mint: ctx.accounts.asset.mint, holder: ctx.accounts.holder.key(), amount });
        Ok(())
    }
}

// ====================================================================== accounts

#[derive(Accounts)]
pub struct Initialize<'info> {
    #[account(mut)]
    pub authority: Signer<'info>,
    #[account(
        init,
        payer = authority,
        space = 8 + Config::INIT_SPACE,
        seeds = [CONFIG_SEED, authority.key().as_ref()],
        bump,
    )]
    pub config: Account<'info, Config>,
    pub rent_mint: InterfaceAccount<'info, Mint>,
    #[account(
        init,
        payer = authority,
        seeds = [RENT_VAULT_SEED, config.key().as_ref()],
        bump,
        token::mint = rent_mint,
        token::authority = config,
        token::token_program = rent_token_program,
    )]
    pub rent_vault: InterfaceAccount<'info, TokenAccount>,
    pub rent_token_program: Interface<'info, TokenInterface>,
    pub system_program: Program<'info, System>,
}

#[derive(Accounts)]
#[instruction(wallet: Pubkey)]
pub struct RegisterInvestor<'info> {
    #[account(mut)]
    pub authority: Signer<'info>,
    #[account(seeds = [CONFIG_SEED, authority.key().as_ref()], bump = config.bump, has_one = authority)]
    pub config: Account<'info, Config>,
    #[account(
        init_if_needed,
        payer = authority,
        space = 8 + Identity::INIT_SPACE,
        seeds = [IDENTITY_SEED, config.key().as_ref(), wallet.as_ref()],
        bump,
    )]
    pub identity: Account<'info, Identity>,
    pub system_program: Program<'info, System>,
}

#[derive(Accounts)]
pub struct SetBlocked<'info> {
    pub authority: Signer<'info>,
    #[account(seeds = [CONFIG_SEED, authority.key().as_ref()], bump = config.bump, has_one = authority)]
    pub config: Account<'info, Config>,
    #[account(mut, seeds = [IDENTITY_SEED, config.key().as_ref(), identity.wallet.as_ref()], bump = identity.bump)]
    pub identity: Account<'info, Identity>,
}

#[derive(Accounts)]
#[instruction(args: AssetArgs)]
pub struct CreateAsset<'info> {
    #[account(mut)]
    pub authority: Signer<'info>,
    #[account(seeds = [CONFIG_SEED, authority.key().as_ref()], bump = config.bump, has_one = authority)]
    pub config: Box<Account<'info, Config>>,
    #[account(
        init,
        payer = authority,
        seeds = [MINT_SEED, config.key().as_ref(), args.code.as_bytes()],
        bump,
        mint::decimals = args.decimals,
        mint::authority = config,
        mint::freeze_authority = config,
        mint::token_program = token_program,
        extensions::transfer_hook::authority = config,
        extensions::transfer_hook::program_id = TRANSFER_HOOK_PROGRAM_ID,
        extensions::permanent_delegate::delegate = config,
    )]
    pub mint: Box<InterfaceAccount<'info, Mint>>,
    #[account(
        init,
        payer = authority,
        space = 8 + Asset::INIT_SPACE,
        seeds = [ASSET_SEED, mint.key().as_ref()],
        bump,
    )]
    pub asset: Box<Account<'info, Asset>>,
    #[account(address = spl_token_2022::ID)]
    pub token_program: Interface<'info, TokenInterface>,
    pub system_program: Program<'info, System>,
}

#[derive(Accounts)]
pub struct Issue<'info> {
    #[account(mut)]
    pub authority: Signer<'info>,
    #[account(seeds = [CONFIG_SEED, authority.key().as_ref()], bump = config.bump, has_one = authority)]
    pub config: Box<Account<'info, Config>>,
    #[account(seeds = [ASSET_SEED, mint.key().as_ref()], bump = asset.bump, has_one = mint, has_one = config)]
    pub asset: Box<Account<'info, Asset>>,
    #[account(mut)]
    pub mint: Box<InterfaceAccount<'info, Mint>>,
    /// CHECK: any wallet; it must have a verified identity, checked below.
    pub recipient: UncheckedAccount<'info>,
    #[account(
        seeds = [IDENTITY_SEED, config.key().as_ref(), recipient.key().as_ref()],
        bump = recipient_identity.bump,
    )]
    pub recipient_identity: Box<Account<'info, Identity>>,
    #[account(
        init_if_needed,
        payer = authority,
        associated_token::mint = mint,
        associated_token::authority = recipient,
        associated_token::token_program = token_program,
    )]
    pub recipient_token: Box<InterfaceAccount<'info, TokenAccount>>,
    #[account(address = spl_token_2022::ID)]
    pub token_program: Interface<'info, TokenInterface>,
    pub associated_token_program: Program<'info, AssociatedToken>,
    pub system_program: Program<'info, System>,
}

#[derive(Accounts)]
pub struct SetFrozen<'info> {
    pub authority: Signer<'info>,
    #[account(seeds = [CONFIG_SEED, authority.key().as_ref()], bump = config.bump, has_one = authority)]
    pub config: Account<'info, Config>,
    pub mint: InterfaceAccount<'info, Mint>,
    #[account(mut, token::mint = mint, token::token_program = token_program)]
    pub holder_token: InterfaceAccount<'info, TokenAccount>,
    #[account(address = spl_token_2022::ID)]
    pub token_program: Interface<'info, TokenInterface>,
}

#[derive(Accounts)]
pub struct ForcedTransfer<'info> {
    pub authority: Signer<'info>,
    #[account(seeds = [CONFIG_SEED, authority.key().as_ref()], bump = config.bump, has_one = authority)]
    pub config: Box<Account<'info, Config>>,
    pub mint: Box<InterfaceAccount<'info, Mint>>,
    #[account(mut, token::mint = mint, token::token_program = token_program)]
    pub from_token: Box<InterfaceAccount<'info, TokenAccount>>,
    #[account(mut, token::mint = mint, token::token_program = token_program)]
    pub to_token: Box<InterfaceAccount<'info, TokenAccount>>,
    #[account(address = spl_token_2022::ID)]
    pub token_program: Interface<'info, TokenInterface>,
}

#[derive(Accounts)]
pub struct PayRent<'info> {
    pub payer: Signer<'info>,
    #[account(seeds = [CONFIG_SEED, config.authority.as_ref()], bump = config.bump)]
    pub config: Box<Account<'info, Config>>,
    #[account(mut, seeds = [ASSET_SEED, asset.mint.as_ref()], bump = asset.bump, has_one = config)]
    pub asset: Box<Account<'info, Asset>>,
    #[account(address = config.rent_mint)]
    pub rent_mint: Box<InterfaceAccount<'info, Mint>>,
    #[account(mut, token::mint = rent_mint, token::authority = payer)]
    pub payer_rent_token: Box<InterfaceAccount<'info, TokenAccount>>,
    #[account(mut, address = config.rent_vault)]
    pub rent_vault: Box<InterfaceAccount<'info, TokenAccount>>,
    pub rent_token_program: Interface<'info, TokenInterface>,
}

#[derive(Accounts)]
pub struct ClaimRent<'info> {
    pub holder: Signer<'info>,
    #[account(seeds = [CONFIG_SEED, config.authority.as_ref()], bump = config.bump)]
    pub config: Box<Account<'info, Config>>,
    #[account(
        seeds = [IDENTITY_SEED, config.key().as_ref(), holder.key().as_ref()],
        bump = holder_identity.bump,
    )]
    pub holder_identity: Box<Account<'info, Identity>>,
    #[account(mut, seeds = [ASSET_SEED, asset.mint.as_ref()], bump = asset.bump, has_one = config)]
    pub asset: Box<Account<'info, Asset>>,
    #[account(
        constraint = holder_flat_token.mint == asset.mint @ RwaError::WrongFlat,
        constraint = holder_flat_token.owner == holder.key() @ RwaError::NotFlatOwner,
        constraint = holder_flat_token.amount == 1 @ RwaError::NotFlatOwner,
    )]
    pub holder_flat_token: Box<InterfaceAccount<'info, TokenAccount>>,
    #[account(address = config.rent_mint)]
    pub rent_mint: Box<InterfaceAccount<'info, Mint>>,
    #[account(mut, token::mint = rent_mint)]
    pub holder_rent_token: Box<InterfaceAccount<'info, TokenAccount>>,
    #[account(mut, address = config.rent_vault)]
    pub rent_vault: Box<InterfaceAccount<'info, TokenAccount>>,
    pub rent_token_program: Interface<'info, TokenInterface>,
}

// ====================================================================== events & errors

#[event]
pub struct InvestorRegistered {
    pub wallet: Pubkey,
    pub country: u16,
}

#[event]
pub struct InvestorBlocked {
    pub wallet: Pubkey,
    pub blocked: bool,
}

#[event]
pub struct AssetCreated {
    pub mint: Pubkey,
    pub kind: AssetKind,
    pub code: String,
}

#[event]
pub struct ForcedTransferEvent {
    pub mint: Pubkey,
    pub from: Pubkey,
    pub to: Pubkey,
    pub amount: u64,
}

#[event]
pub struct RentPaid {
    pub mint: Pubkey,
    pub payer: Pubkey,
    pub amount: u64,
}

#[event]
pub struct RentClaimed {
    pub mint: Pubkey,
    pub holder: Pubkey,
    pub amount: u64,
}

#[error_code]
pub enum RwaError {
    #[msg("Wallet is not KYC-verified or is blocked")]
    NotVerified,
    #[msg("Issuance would exceed the asset's maximum supply")]
    ExceedsMaxSupply,
    #[msg("Invalid asset parameters")]
    InvalidAsset,
    #[msg("Rent can only be paid for a flat")]
    NotAFlat,
    #[msg("Token account is not for this flat")]
    WrongFlat,
    #[msg("Signer does not own this flat")]
    NotFlatOwner,
    #[msg("No rent to claim")]
    NothingToClaim,
    #[msg("Arithmetic overflow")]
    Overflow,
}
