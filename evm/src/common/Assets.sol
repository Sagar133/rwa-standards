// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

/// @title Assets
/// @notice The demo portfolio every standard in this repo tokenizes, so the tabs compare
///         like with like:
///         - 5 listed stocks (fungible, pay dividends)
///         - 1 land parcel of 100 sqft (unique, divisible by square foot)
///         - 5 storage buildings with 40 flats in total; each flat is owned and earns rent
/// @dev Tickers are sample data for a demo, not real issuances.
library Assets {
    uint256 internal constant STOCK_COUNT = 5;
    uint256 internal constant LAND_SQFT = 100;
    uint256 internal constant BUILDING_COUNT = 5;

    /// @dev Monthly rent is quoted in USDC base units (6 decimals).
    uint256 internal constant USDC = 1e6;

    function stock(uint256 i) internal pure returns (string memory name, string memory symbol) {
        if (i == 0) return ("Tokenized Apple Inc.", "tAAPL");
        if (i == 1) return ("Tokenized Microsoft Corp.", "tMSFT");
        if (i == 2) return ("Tokenized NVIDIA Corp.", "tNVDA");
        if (i == 3) return ("Tokenized Tesla Inc.", "tTSLA");
        if (i == 4) return ("Tokenized Amazon.com Inc.", "tAMZN");
        revert("stock index");
    }

    /// @notice Building `b` (1-based) has `flats` units renting for `monthlyRent` USDC each.
    function building(uint256 b) internal pure returns (uint256 flats, uint256 monthlyRent) {
        if (b == 1) return (4, 400 * USDC);
        if (b == 2) return (6, 450 * USDC);
        if (b == 3) return (8, 500 * USDC);
        if (b == 4) return (10, 550 * USDC);
        if (b == 5) return (12, 600 * USDC);
        revert("building index");
    }

    /// @notice Global flat id: building * 1000 + flat number (both 1-based). Flat 3 in
    ///         building 2 is 2003.
    function flatId(uint256 b, uint256 flat) internal pure returns (uint256) {
        return b * 1000 + flat;
    }

    function buildingOf(uint256 id) internal pure returns (uint256) {
        return id / 1000;
    }
}
