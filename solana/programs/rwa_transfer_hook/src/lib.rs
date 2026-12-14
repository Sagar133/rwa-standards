//! rwa_transfer_hook: the compliance check Token-2022 runs on every transfer of an RWA mint.
//!
//! Rules (the Solana counterpart of ERC-7943 `canSend` / `canReceive`):
//! - the destination wallet must have a verified, unblocked `Identity` in `rwa_registry`;
//! - the source wallet must too, unless the transfer is signed by the registry's config PDA
//!   (the mint's permanent delegate), i.e. an enforcement `forced_transfer`.
//!
//! Freezes are not checked here: Token-2022 itself rejects transfers from frozen accounts.

use anchor_lang::prelude::*;
use anchor_spl::token_2022::spl_token_2022::{
    extension::{transfer_hook::TransferHookAccount, BaseStateWithExtensions, StateWithExtensions},
    state::Account as SplTokenAccount,
};
use anchor_spl::token_interface::{Mint, TokenAccount};
use rwa_registry::{Identity, CONFIG_SEED, IDENTITY_SEED};
use spl_discriminator::SplDiscriminate;
use spl_tlv_account_resolution::{account::ExtraAccountMeta, seeds::Seed, state::ExtraAccountMetaList};
use spl_transfer_hook_interface::instruction::ExecuteInstruction;

declare_id!("HvWNepyrrjHK5pmWhyeeVTGsVej7EnteNWvM83HVMMHZ");

pub const EXTRA_METAS_SEED: &[u8] = b"extra-account-metas";
const EXTRA_METAS_LEN: usize = 4;

// Account indexes in the Execute instruction:
// 0 source token, 1 mint, 2 destination token, 3 owner/authority, 4 extra-meta list,
// then the extras below: 5 registry program, 6 source identity, 7 destination identity,
// 8 registry config.
fn extra_account_metas() -> Result<Vec<ExtraAccountMeta>> {
    Ok(vec![
        ExtraAccountMeta::new_with_pubkey(&rwa_registry::ID, false, false)?,
        // ["identity", source_token.owner]; the owner sits at byte 32 of a token account
        ExtraAccountMeta::new_external_pda_with_seeds(
            5,
            &[
                Seed::Literal { bytes: IDENTITY_SEED.to_vec() },
                Seed::AccountData { account_index: 0, data_index: 32, length: 32 },
            ],
            false,
            false,
        )?,
        // ["identity", destination_token.owner]
        ExtraAccountMeta::new_external_pda_with_seeds(
            5,
            &[
                Seed::Literal { bytes: IDENTITY_SEED.to_vec() },
                Seed::AccountData { account_index: 2, data_index: 32, length: 32 },
            ],
            false,
            false,
        )?,
        ExtraAccountMeta::new_external_pda_with_seeds(
            5,
            &[Seed::Literal { bytes: CONFIG_SEED.to_vec() }],
            false,
            false,
        )?,
    ])
}

#[program]
pub mod rwa_transfer_hook {
    use super::*;

    /// Writes the extra-account list for `mint`. Permissionless: the content is fixed, so
    /// anyone may pay to create it.
    pub fn initialize_extra_account_meta_list(ctx: Context<InitializeExtraAccountMetaList>) -> Result<()> {
        let metas = extra_account_metas()?;
        let mut data = ctx.accounts.extra_account_meta_list.try_borrow_mut_data()?;
        ExtraAccountMetaList::init::<ExecuteInstruction>(&mut data, &metas)?;
        Ok(())
    }

    #[instruction(discriminator = ExecuteInstruction::SPL_DISCRIMINATOR_SLICE)]
    pub fn transfer_hook(ctx: Context<TransferHook>, _amount: u64) -> Result<()> {
        // Only Token-2022, in the middle of a transfer, may drive this.
        assert_is_transferring(&ctx.accounts.source_token.to_account_info())?;

        let forced = ctx.accounts.owner.key() == ctx.accounts.config.key();
        if !forced {
            require!(is_allowed(&ctx.accounts.source_identity)?, HookError::SenderNotVerified);
        }
        require!(is_allowed(&ctx.accounts.destination_identity)?, HookError::ReceiverNotVerified);
        Ok(())
    }
}

fn assert_is_transferring(source: &AccountInfo) -> Result<()> {
    let data = source.try_borrow_data()?;
    let account = StateWithExtensions::<SplTokenAccount>::unpack(&data)?;
    let ext = account.get_extension::<TransferHookAccount>()?;
    require!(bool::from(ext.transferring), HookError::NotTransferring);
    Ok(())
}

/// An identity PDA that was never created means "not verified", not an error.
fn is_allowed(identity: &AccountInfo) -> Result<bool> {
    if identity.owner != &rwa_registry::ID || identity.data_is_empty() {
        return Ok(false);
    }
    let data = identity.try_borrow_data()?;
    let id = Identity::try_deserialize(&mut &data[..])?;
    Ok(id.is_allowed())
}

#[derive(Accounts)]
pub struct InitializeExtraAccountMetaList<'info> {
    #[account(mut)]
    pub payer: Signer<'info>,
    /// CHECK: TLV data written by `ExtraAccountMetaList::init`.
    #[account(
        init,
        payer = payer,
        space = ExtraAccountMetaList::size_of(EXTRA_METAS_LEN).unwrap(),
        seeds = [EXTRA_METAS_SEED, mint.key().as_ref()],
        bump,
    )]
    pub extra_account_meta_list: AccountInfo<'info>,
    pub mint: InterfaceAccount<'info, Mint>,
    pub system_program: Program<'info, System>,
}

#[derive(Accounts)]
pub struct TransferHook<'info> {
    #[account(token::mint = mint)]
    pub source_token: InterfaceAccount<'info, TokenAccount>,
    pub mint: InterfaceAccount<'info, Mint>,
    #[account(token::mint = mint)]
    pub destination_token: InterfaceAccount<'info, TokenAccount>,
    /// CHECK: owner or delegate signing the transfer.
    pub owner: UncheckedAccount<'info>,
    /// CHECK: address checked by seeds.
    #[account(seeds = [EXTRA_METAS_SEED, mint.key().as_ref()], bump)]
    pub extra_account_meta_list: UncheckedAccount<'info>,
    /// CHECK: fixed address.
    #[account(address = rwa_registry::ID)]
    pub registry_program: UncheckedAccount<'info>,
    /// CHECK: may not exist (unverified wallet); parsed in `is_allowed`.
    #[account(seeds = [IDENTITY_SEED, source_token.owner.as_ref()], bump, seeds::program = rwa_registry::ID)]
    pub source_identity: UncheckedAccount<'info>,
    /// CHECK: as above.
    #[account(seeds = [IDENTITY_SEED, destination_token.owner.as_ref()], bump, seeds::program = rwa_registry::ID)]
    pub destination_identity: UncheckedAccount<'info>,
    /// CHECK: address checked by seeds; compared against `owner` to detect enforcement.
    #[account(seeds = [CONFIG_SEED], bump, seeds::program = rwa_registry::ID)]
    pub config: UncheckedAccount<'info>,
}

#[error_code]
pub enum HookError {
    #[msg("Hook called outside a Token-2022 transfer")]
    NotTransferring,
    #[msg("Sender is not KYC-verified or is blocked")]
    SenderNotVerified,
    #[msg("Receiver is not KYC-verified or is blocked")]
    ReceiverNotVerified,
}
