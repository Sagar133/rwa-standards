// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

import {Base} from "./Base.t.sol";
import {TestUSDC} from "../src/common/TestUSDC.sol";
import {URWA721} from "../src/erc7943/URWA721.sol";
import {URWA1155} from "../src/erc7943/URWA1155.sol";
import {Assets} from "../src/common/Assets.sol";

/// @notice The entry points the browser Studio uses to create user-defined assets.
contract StudioTest is Base {
    function test_testUsdcFaucet() public {
        TestUSDC t = new TestUSDC();
        vm.prank(alice);
        t.faucet();
        assertEq(t.balanceOf(alice), 10_000e6);
        assertEq(t.decimals(), 6);
    }

    function test_createParcelSkipsTakenIds() public {
        vm.startPrank(issuer);
        URWA721 land = new URWA721(registry, issuer);
        land.mintParcel(alice, 1, URWA721.Parcel(100, "A", bytes32(0)));
        uint256 id = land.createParcel(alice, URWA721.Parcel(250, "B", bytes32(0)));
        vm.stopPrank();
        assertEq(id, 2);
        (uint32 sqft,,) = land.parcels(2);
        assertEq(sqft, 250);
    }

    function test_createBuildingCustomFlats() public {
        vm.startPrank(issuer);
        URWA1155 flats = new URWA1155(registry, usdc, issuer, "");
        uint256 b1 = flats.createBuilding(alice, "Depot North", 3, 700e6, 1);
        uint256 b2 = flats.createBuilding(bob, "Depot South", 20, 300e6, 1);
        vm.stopPrank();
        assertEq(b1, 1);
        assertEq(b2, 2);
        assertEq(flats.balanceOf(alice, Assets.flatId(1, 3)), 1);
        assertEq(flats.balanceOf(bob, Assets.flatId(2, 20)), 1);
        (string memory name, uint32 n, uint256 rent) = flats.buildings(2);
        assertEq(name, "Depot South");
        assertEq(n, 20);
        assertEq(rent, 300e6);
    }

    function test_createBuildingRejectsBadFlatCount() public {
        vm.startPrank(issuer);
        URWA1155 flats = new URWA1155(registry, usdc, issuer, "");
        vm.expectRevert(abi.encodeWithSelector(URWA1155.InvalidFlatCount.selector, 1000));
        flats.createBuilding(alice, "Too big", 1000, 1, 1);
        vm.stopPrank();
    }
}
