// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

import {console} from "forge-std/console.sol";
import {Base} from "./Base.t.sol";
import {URWA20} from "../src/erc7943/URWA20.sol";
import {URWA721} from "../src/erc7943/URWA721.sol";
import {URWA1155} from "../src/erc7943/URWA1155.sol";
import {T3643Token} from "../src/erc3643/T3643Token.sol";
import {ModularCompliance, CountryRestrictModule, MaxBalanceModule} from "../src/erc3643/ModularCompliance.sol";
import {SecurityToken1400} from "../src/erc1400/SecurityToken1400.sol";
import {BuildingVault} from "../src/erc4626/BuildingVault.sol";
import {Assets} from "../src/common/Assets.sol";

/// @notice Like-for-like cost of one compliant transfer to a holder with a zero balance,
///         sender already holding. `forge test --mt test_gas -vv` prints the table used in
///         docs/index.html.
contract GasCompareTest is Base {
    URWA20 internal u20;
    URWA721 internal u721;
    URWA1155 internal u1155;
    T3643Token internal t;
    SecurityToken1400 internal s;
    BuildingVault internal v;

    // setUp runs in its own transaction, so each test starts with cold storage: a fair,
    // first-transfer-of-the-block comparison.
    function setUp() public override {
        super.setUp();
        vm.startPrank(issuer);
        u20 = new URWA20("S", "S", registry, usdc, issuer);
        u20.mint(alice, 100e18);
        u721 = new URWA721(registry, issuer);
        u721.mintParcel(alice, 1, URWA721.Parcel(100, "SY", bytes32(0)));
        u1155 = new URWA1155(registry, usdc, issuer, "");
        u1155.createBuilding(alice, "B1", 4, 400e6, 1);

        ModularCompliance c = new ModularCompliance(issuer);
        c.addModule(new CountryRestrictModule(registry, issuer));
        c.addModule(new MaxBalanceModule(issuer));
        t = new T3643Token("S", "S", 18, registry, c, usdc, issuer);
        c.bindToken(address(t));
        t.mint(alice, 100e18);

        s = new SecurityToken1400("P", "P", registry, usdc, issuer);
        s.issueByPartition("STOCK:tAAPL", alice, 100e18, "");

        v = new BuildingVault(usdc, "B", "B", registry, 1, issuer);
        vm.stopPrank();
        usdc.mint(alice, 1_000e6);
        vm.startPrank(alice);
        usdc.approve(address(v), 1_000e6);
        v.deposit(1_000e6, alice);
        vm.stopPrank();
    }

    function test_gas_urwa20() public {
        vm.prank(alice);
        uint256 g = gasleft();
        u20.transfer(bob, 1e18);
        console.log("ERC-20 + ERC-7943 (stock)     ", g - gasleft());
    }

    function test_gas_urwa721() public {
        vm.prank(alice);
        uint256 g = gasleft();
        u721.transferFrom(alice, bob, 1);
        console.log("ERC-721 + ERC-7943 (land)     ", g - gasleft());
    }

    function test_gas_urwa1155() public {
        vm.prank(alice);
        uint256 g = gasleft();
        u1155.safeTransferFrom(alice, bob, Assets.flatId(1, 1), 1, "");
        console.log("ERC-1155 + ERC-7943 (flat)    ", g - gasleft());
    }

    function test_gas_t3643() public {
        vm.prank(alice);
        uint256 g = gasleft();
        t.transfer(bob, 1e18);
        console.log("ERC-3643, 2 modules (stock)   ", g - gasleft());
    }

    function test_gas_st1400() public {
        vm.prank(alice);
        uint256 g = gasleft();
        s.transferByPartition("STOCK:tAAPL", bob, 1e18, "");
        console.log("ERC-1400 by partition (stock) ", g - gasleft());
    }

    function test_gas_vault() public {
        vm.prank(alice);
        uint256 g = gasleft();
        v.transfer(bob, 1e18);
        console.log("ERC-4626 share (building)     ", g - gasleft());
    }
}
