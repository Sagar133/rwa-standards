use anchor_lang::prelude::*;

use crate::RwaError;

#[account]
#[derive(InitSpace)]
pub struct Config {
    /// Issuer / transfer agent. Signs registry and enforcement actions.
    pub authority: Pubkey,
    /// Stablecoin used for rent (e.g. USDC).
    pub rent_mint: Pubkey,
    /// Program-owned token account holding rent until it is claimed.
    pub rent_vault: Pubkey,
    pub bump: u8,
}

/// KYC record, PDA `["identity", config, wallet]`. Read by the transfer hook on every transfer.
#[account]
#[derive(InitSpace)]
pub struct Identity {
    pub wallet: Pubkey,
    /// ISO-3166 numeric (356 = India, 840 = USA).
    pub country: u16,
    pub verified: bool,
    pub blocked: bool,
    pub bump: u8,
}

impl Identity {
    pub fn is_allowed(&self) -> bool {
        self.verified && !self.blocked
    }
}

#[derive(AnchorSerialize, AnchorDeserialize, Clone, Copy, PartialEq, Eq, InitSpace, Debug)]
pub enum AssetKind {
    /// Listed equity. Fungible, fractional (6 decimals).
    Stock,
    /// Land parcel. `max_supply` 1 = one title NFT, or = `sqft` to fractionalise by sqft.
    Land,
    /// One flat in a storage building. Always an NFT: decimals 0, supply 1.
    Flat,
}

/// On-chain facts about the real-world asset behind a mint, PDA `["asset", mint]`.
#[account]
#[derive(InitSpace)]
pub struct Asset {
    /// The issuer config this asset belongs to.
    pub config: Pubkey,
    pub kind: AssetKind,
    /// Short code, also the mint seed: "tAAPL", "LAND-L1", "B2-F03".
    #[max_len(16)]
    pub code: String,
    pub mint: Pubkey,
    pub max_supply: u64,
    pub sqft: u32,
    pub building: u8,
    pub flat: u8,
    /// Expected monthly rent in rent-mint base units (flats only).
    pub monthly_rent: u64,
    pub rent_unclaimed: u64,
    pub rent_paid_total: u64,
    pub bump: u8,
}

#[derive(AnchorSerialize, AnchorDeserialize, Clone)]
pub struct AssetArgs {
    pub kind: AssetKind,
    pub code: String,
    pub decimals: u8,
    pub max_supply: u64,
    pub sqft: u32,
    pub building: u8,
    pub flat: u8,
    pub monthly_rent: u64,
}

impl AssetArgs {
    pub fn validate(&self) -> Result<()> {
        require!(!self.code.is_empty() && self.code.len() <= 16, RwaError::InvalidAsset);
        match self.kind {
            AssetKind::Stock => require!(self.max_supply > 0, RwaError::InvalidAsset),
            AssetKind::Land => {
                require!(self.decimals == 0 && self.sqft > 0, RwaError::InvalidAsset);
                require!(
                    self.max_supply == 1 || self.max_supply == u64::from(self.sqft),
                    RwaError::InvalidAsset
                );
            }
            AssetKind::Flat => {
                require!(self.decimals == 0 && self.max_supply == 1, RwaError::InvalidAsset);
                require!(self.building >= 1 && self.flat >= 1, RwaError::InvalidAsset);
            }
        }
        Ok(())
    }
}
