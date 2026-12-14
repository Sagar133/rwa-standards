// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @title TestUSDC
/// @notice TESTNET ONLY. A 6-decimal stand-in for USDC with an open faucet, so the Studio
///         can pay rent and dividends on any testnet without a real stablecoin.
contract TestUSDC is ERC20 {
    uint256 public constant FAUCET_AMOUNT = 10_000e6;

    constructor() ERC20("Test USD Coin", "tUSDC") {}

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    /// @notice Anyone gets 10,000 tUSDC.
    function faucet() external {
        _mint(msg.sender, FAUCET_AMOUNT);
    }
}
