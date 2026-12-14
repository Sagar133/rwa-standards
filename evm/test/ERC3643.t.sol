// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

import {Base} from "./Base.t.sol";
import {T3643Token} from "../src/erc3643/T3643Token.sol";
import {ModularCompliance, CountryRestrictModule, MaxBalanceModule} from "../src/erc3643/ModularCompliance.sol";
import {Assets} from "../src/common/Assets.sol";

contract ERC3643Test is Base {
    CountryRestrictModule internal countryModule;
    MaxBalanceModule internal maxBalanceModule;

    T3643Token[5] internal stocks;
    T3643Token internal land; // 100 units, 1 unit = 1 sqft
    T3643Token[5] internal buildings; // supply = number of flats

    function setUp() public override {
        super.setUp();
        vm.startPrank(issuer);
        countryModule = new CountryRestrictModule(registry, issuer);
        maxBalanceModule = new MaxBalanceModule(issuer);

        for (uint256 i; i < Assets.STOCK_COUNT; ++i) {
            (string memory n, string memory s) = Assets.stock(i);
            stocks[i] = _deploy(n, s, 18, 0);
            stocks[i].mint(alice, 1_000e18);
        }

        land = _deploy("Land L1 (sqft)", "L1SQFT", 0, 50); // no buyer above 50 sqft
        land.mint(issuer, 50);
        land.mint(alice, 50);

        for (uint256 b = 1; b <= Assets.BUILDING_COUNT; ++b) {
            (uint256 flatsInBuilding,) = Assets.building(b);
            buildings[b - 1] = _deploy("Storage Building", "BLDG", 0, 0);
            buildings[b - 1].mint(alice, flatsInBuilding);
        }
        vm.stopPrank();
    }

    function _deploy(string memory n, string memory s, uint8 dec, uint256 maxBal) internal returns (T3643Token t) {
        ModularCompliance c = new ModularCompliance(issuer);
        c.addModule(countryModule);
        c.addModule(maxBalanceModule);
        countryModule.setRestricted(address(c), RESTRICTED, true);
        maxBalanceModule.setMaxBalance(address(c), maxBal);
        t = new T3643Token(n, s, dec, registry, c, usdc, issuer);
        c.bindToken(address(t));
    }

    function test_stock_transferAndIdentityGate() public {
        vm.startPrank(alice);
        stocks[0].transfer(bob, 5e18);
        vm.expectRevert(abi.encodeWithSelector(T3643Token.NotVerified.selector, carol));
        stocks[0].transfer(carol, 1e18);
        vm.stopPrank();
    }

    function test_compliance_countryRestriction() public {
        // dave is KYC'd, but from a jurisdiction the offering excludes
        assertFalse(stocks[0].canTransfer(alice, dave, 1e18));
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(T3643Token.ComplianceFailed.selector, alice, dave, 1e18));
        stocks[0].transfer(dave, 1e18);
    }

    function test_land_maxBalancePerInvestor() public {
        assertEq(land.decimals(), 0);
        assertEq(land.totalSupply(), Assets.LAND_SQFT);
        vm.prank(issuer);
        land.transfer(bob, 50); // bob now holds 50 sqft, the cap
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(T3643Token.ComplianceFailed.selector, alice, bob, 1));
        land.transfer(bob, 1);
    }

    function test_freezeWalletAndPartial() public {
        vm.startPrank(issuer);
        stocks[1].freezePartialTokens(alice, 600e18);
        vm.stopPrank();
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(T3643Token.InsufficientFreeBalance.selector, alice, 401e18, 400e18));
        stocks[1].transfer(bob, 401e18);

        vm.prank(issuer);
        stocks[1].setAddressFrozen(alice, true);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(T3643Token.WalletFrozen.selector, alice));
        stocks[1].transfer(bob, 1e18);
    }

    function test_pause() public {
        vm.prank(issuer);
        stocks[2].pause();
        vm.prank(alice);
        vm.expectRevert(T3643Token.TokenPaused.selector);
        stocks[2].transfer(bob, 1e18);
    }

    function test_recoveryAddress_movesBalanceAndFreezes() public {
        address aliceNew = makeAddr("alice-new-wallet");
        vm.startPrank(issuer);
        registry.register(aliceNew, INDIA);
        stocks[3].freezePartialTokens(alice, 100e18);
        stocks[3].recoveryAddress(alice, aliceNew);
        vm.stopPrank();
        assertEq(stocks[3].balanceOf(aliceNew), 1_000e18);
        assertEq(stocks[3].getFrozenTokens(aliceNew), 100e18);
        assertEq(stocks[3].balanceOf(alice), 0);
    }

    function test_building_rentSplitByUnitsHeld() public {
        T3643Token b2 = buildings[1]; // 6 flats, 450 USDC each
        (uint256 n, uint256 rent) = Assets.building(2);
        vm.prank(alice);
        b2.transfer(bob, 2); // bob owns 2 of 6 units

        _payAs(tenant, address(b2), n * rent);
        vm.prank(tenant);
        b2.payYield(0, n * rent);

        assertEq(b2.claimableYield(0, bob), 2 * rent);
        assertEq(b2.claimableYield(0, alice), 4 * rent);
        // Limitation: a unit is "a sixth of building 2", not "flat 3". See docs.
    }

    function test_land_issuerTreasuryExemptFromCap() public {
        vm.startPrank(issuer);
        T3643Token plot = _deploy("Plot 2", "P2SQ", 0, 50);
        maxBalanceModule.setExempt(address(plot.compliance()), issuer, true);
        plot.mint(issuer, 100); // treasury holds the whole plot
        plot.transfer(bob, 50); // a buyer still stops at the cap
        vm.expectRevert(abi.encodeWithSelector(T3643Token.ComplianceFailed.selector, issuer, bob, 1));
        plot.transfer(bob, 1);
        vm.stopPrank();
    }
}
