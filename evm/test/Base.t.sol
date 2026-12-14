// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IdentityRegistry} from "../src/common/IdentityRegistry.sol";

contract MockUSDC is ERC20 {
    constructor() ERC20("USD Coin (mock)", "USDC") {}

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// @dev Shared cast: an issuer, two verified Indian investors, one unverified wallet and one
///      verified wallet from a restricted jurisdiction.
abstract contract Base is Test {
    uint16 internal constant INDIA = 356;
    uint16 internal constant USA = 840;
    uint16 internal constant RESTRICTED = 408;

    address internal issuer = makeAddr("issuer");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal carol = makeAddr("carol-unverified");
    address internal dave = makeAddr("dave-restricted");
    address internal tenant = makeAddr("tenant");

    IdentityRegistry internal registry;
    MockUSDC internal usdc;

    function setUp() public virtual {
        registry = new IdentityRegistry(issuer);
        usdc = new MockUSDC();
        vm.startPrank(issuer);
        registry.register(issuer, INDIA);
        registry.register(alice, INDIA);
        registry.register(bob, USA);
        registry.register(dave, RESTRICTED);
        vm.stopPrank();
        usdc.mint(tenant, 1_000_000e6);
        usdc.mint(issuer, 1_000_000e6);
    }

    function _payAs(address payer, address spender, uint256 amount) internal {
        vm.prank(payer);
        usdc.approve(spender, amount);
    }
}
