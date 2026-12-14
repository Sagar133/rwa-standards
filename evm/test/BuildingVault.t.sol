// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

import {Base} from "./Base.t.sol";
import {BuildingVault, IERC7540Operator, IERC7540Redeem} from "../src/erc4626/BuildingVault.sol";
import {Assets} from "../src/common/Assets.sol";

contract BuildingVaultTest is Base {
    BuildingVault[5] internal vaults;
    address internal seller = makeAddr("property-seller");

    uint256 internal constant PRICE = 100_000e6; // purchase price per building in USDC

    function setUp() public override {
        super.setUp();
        usdc.mint(alice, 1_000_000e6);
        usdc.mint(bob, 1_000_000e6);
        for (uint256 b = 1; b <= Assets.BUILDING_COUNT; ++b) {
            BuildingVault v = new BuildingVault(usdc, "Building share", "BLDG", registry, b, issuer);
            vaults[b - 1] = v;
            // alice funds 75%, bob 25%, then the manager buys the building
            _deposit(alice, v, 75_000e6);
            _deposit(bob, v, 25_000e6);
            vm.prank(issuer);
            v.acquire(seller, PRICE);
        }
    }

    function _deposit(address who, BuildingVault v, uint256 amount) internal {
        vm.startPrank(who);
        usdc.approve(address(v), amount);
        v.deposit(amount, who);
        vm.stopPrank();
    }

    function test_interfaceIds() public view {
        assertEq(type(IERC7540Operator).interfaceId, bytes4(0xe3bc4e65));
        assertEq(type(IERC7540Redeem).interfaceId, bytes4(0x620ee8e4));
        assertTrue(vaults[0].supportsInterface(0x620ee8e4));
    }

    function test_navAfterAcquisition() public view {
        BuildingVault v = vaults[0];
        assertEq(v.idleCash(), 0);
        assertEq(v.propertyValue(), PRICE);
        assertEq(v.totalAssets(), PRICE);
        assertApproxEqAbs(v.convertToAssets(v.balanceOf(alice)), 75_000e6, 1);
    }

    function test_rentRaisesSharePrice() public {
        BuildingVault v = vaults[2]; // building 3: 8 flats x 500
        (uint256 n, uint256 rent) = Assets.building(3);
        uint256 before = v.convertToAssets(1e18);

        _payAs(tenant, address(v), n * rent);
        vm.prank(tenant);
        v.payRent(n * rent); // one month of full occupancy = 4,000 USDC

        assertGt(v.convertToAssets(1e18), before);
        assertApproxEqAbs(v.convertToAssets(v.balanceOf(alice)), 75_000e6 + 3_000e6, 1);
        assertApproxEqAbs(v.convertToAssets(v.balanceOf(bob)), 25_000e6 + 1_000e6, 1);
    }

    function test_asyncRedeemLifecycle() public {
        BuildingVault v = vaults[0];
        (uint256 n, uint256 rent) = Assets.building(1);
        for (uint256 m; m < 12; ++m) {
            _payAs(tenant, address(v), n * rent);
            vm.prank(tenant);
            v.payRent(n * rent); // a year of rent: 19,200 USDC of cash in the vault
        }

        uint256 shares = v.balanceOf(bob);
        vm.prank(bob);
        v.requestRedeem(shares, bob, bob);
        assertEq(v.pendingRedeemRequest(0, bob), shares);
        assertEq(v.balanceOf(bob), 0);

        vm.expectRevert(BuildingVault.AsyncOnly.selector);
        v.previewRedeem(shares);

        // 25% of NAV (100k + 19.2k) = 29.8k, but only 19.2k is cash: partial fulfilment
        vm.prank(issuer);
        vm.expectRevert();
        v.fulfillRedeem(bob, shares);

        vm.prank(issuer);
        uint256 assets = v.fulfillRedeem(bob, shares / 2);
        assertApproxEqAbs(assets, 14_900e6, 1);
        assertEq(v.claimableRedeemRequest(0, bob), shares / 2);

        uint256 balBefore = usdc.balanceOf(bob);
        vm.prank(bob);
        v.redeem(shares / 2, bob, bob);
        assertEq(usdc.balanceOf(bob) - balBefore, assets);
        assertEq(v.pendingRedeemRequest(0, bob), shares - shares / 2);
    }

    function test_operatorCanClaimForController() public {
        BuildingVault v = vaults[1];
        _payAs(tenant, address(v), 50_000e6);
        vm.prank(tenant);
        v.payRent(50_000e6);

        address op = makeAddr("operator");
        vm.startPrank(alice);
        v.setOperator(op, true);
        vm.stopPrank();
        uint256 shares = v.balanceOf(alice) / 10;
        vm.prank(op);
        v.requestRedeem(shares, alice, alice);
        vm.prank(issuer);
        v.fulfillRedeem(alice, shares);
        vm.prank(op);
        v.redeem(shares, op, alice);
        assertGt(usdc.balanceOf(op), 0);
    }

    function test_sharesAreKycGated() public {
        BuildingVault v = vaults[3];
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(BuildingVault.NotVerified.selector, carol));
        v.transfer(carol, 1e18);
    }
}
