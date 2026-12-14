//! rwa_transfer_hook: the compliance check Token-2022 runs on every transfer of an RWA mint.
//!
//! Rules (the Solana counterpart of ERC-7943 `canSend` / `canReceive`):
//! - the destination wallet must have a verified, unblocked `Identity` under the mint's issuer;
//! - the source wallet must too, unless the transfer is signed by the issuer's config PDA
//!   (the mint's permanent delegate), i.e. an enforcement `forced_transfer`.
//!
//! The issuer is found from the mint itself: every RWA mint's mint authority is its issuer's
//! config PDA, so identities resolve as `["identity", mint.mint_authority, wallet]`.
//! Freezes are not checked here: Token-2022 itself rejects transfers from frozen accounts.

use anchor_lang::prelude::*;
use anchor_spl::token_2022::spl_token_2022::{
    extension::{transfer_hook::TransferHookAccount, BaseStateWithExtensions, StateWithExtensions},
    state::Account as SplTokenAccount,
};
use anchor_spl::token_interface::{Mint, TokenAccount};
use rwa_registry::{Identity, IDENTITY_SEED};
use spl_discriminator::SplDiscriminate;
use spl_tlv_account_resolution::{account::ExtraAccountMeta, seeds::Seed, state::ExtraAccountMetaList};
use spl_transfer_hook_interface::instruction::ExecuteInstruction;

declare_id!("HvWNepyrrjHK5pmWhyeeVTGsVej7EnteNWvM83HVMMHZ");

pub const EXTRA_METAS_SEED: &[u8] = b"extra-account-metas";
const EXTRA_METAS_LEN: usize = 3;

// Account indexes in the Execute instruction:
// 0 source token, 1 mint, 2 destination token, 3 owner/authority, 4 extra-meta list,
// then the extras below: 5 registry program, 6 source identity, 7 destination identity.
//
// Byte offsets: a mint's `mint_authority` is a COption<Pubkey> at 0..36 (4-byte tag, then the
// key at 4); a token account's owner is at 32..64.
fn extra_account_metas() -> Result<Vec<ExtraAccountMeta>> {
    let identity_of = |token_index: u8| -> Result<ExtraAccountMeta> {
        Ok(ExtraAccountMeta::new_external_pda_with_seeds(
            5,
            &[
                Seed::Literal { bytes: IDENTITY_SEED.to_vec() },
                Seed::AccountData { account_index: 1, data_index: 4, length: 32 },
                Seed::AccountData { account_index: token_index, data_index: 32, length: 32 },
            ],
            false,
            false,
        )?)
    };
    Ok(vec![
        ExtraAccountMeta::new_with_pubkey(&rwa_registry::ID, false, false)?,
        identity_of(0)?,
        identity_of(2)?,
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

        let issuer_config: Option<Pubkey> = ctx.accounts.mint.mint_authority.into();
        let issuer_config = issuer_config.ok_or(HookError::NoIssuer)?;
        let a = &ctx.accounts;
        check_identity_address(&a.source_identity, &issuer_config, &a.source_token.owner)?;
        check_identity_address(&a.destination_identity, &issuer_config, &a.destination_token.owner)?;

        let forced = a.owner.key() == issuer_config;
        if !forced {
            require!(is_allowed(&a.source_identity)?, HookError::SenderNotVerified);
        }
        require!(is_allowed(&a.destination_identity)?, HookError::ReceiverNotVerified);
        Ok(())
    }
}

fn check_identity_address(identity: &AccountInfo, config: &Pubkey, wallet: &Pubkey) -> Result<()> {
    let (expected, _) =
        Pubkey::find_program_address(&[IDENTITY_SEED, config.as_ref(), wallet.as_ref()], &rwa_registry::ID);
    require_keys_eq!(identity.key(), expected, HookError::WrongIdentityAccount);
    Ok(())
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
    /// CHECK: `["identity", issuer config, source owner]`, checked in the handler; may not exist.
    pub source_identity: UncheckedAccount<'info>,
    /// CHECK: as above, for the destination owner.
    pub destination_identity: UncheckedAccount<'info>,
}

#[error_code]
pub enum HookError {
    #[msg("Hook called outside a Token-2022 transfer")]
    NotTransferring,
    #[msg("Sender is not KYC-verified or is blocked")]
    SenderNotVerified,
    #[msg("Receiver is not KYC-verified or is blocked")]
    ReceiverNotVerified,
    #[msg("Mint has no mint authority, so no issuer")]
    NoIssuer,
    #[msg("Identity account does not match the issuer and wallet")]
    WrongIdentityAccount,
}
