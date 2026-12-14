// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

import {Base} from "./Base.t.sol";
import {URWA20} from "../src/erc7943/URWA20.sol";
import {URWA721} from "../src/erc7943/URWA721.sol";
import {URWA1155} from "../src/erc7943/URWA1155.sol";
import {IERC7943Fungible, IERC7943NonFungible, IERC7943MultiToken} from "../src/erc7943/IERC7943.sol";
import {Assets} from "../src/common/Assets.sol";

contract ERC7943Test is Base {
    URWA20[5] internal stocks;
    URWA721 internal land;
    URWA1155 internal flats;

    function setUp() public override {
        super.setUp();
        vm.startPrank(issuer);
        for (uint256 i; i < Assets.STOCK_COUNT; ++i) {
            (string memory n, string memory s) = Assets.stock(i);
            stocks[i] = new URWA20(n, s, registry, usdc, issuer);
            stocks[i].mint(alice, 1_000e18);
        }
        land = new URWA721(registry, issuer);
        land.mintParcel(alice, 1, URWA721.Parcel({sqft: 100, surveyNumber: "SY-42/1A", deedHash: keccak256("deed")}));
        flats = new URWA1155(registry, usdc, issuer, "ipfs://flats/{id}.json");
        for (uint256 b = 1; b <= Assets.BUILDING_COUNT; ++b) {
            (uint256 n, uint256 rent) = Assets.building(b);
            flats.createBuilding(alice, "Storage building", n, rent, 1);
        }
        vm.stopPrank();
    }

    // ------------------------------------------------------------ interface ids from the spec

    function test_interfaceIdsMatchSpec() public view {
        assertEq(type(IERC7943Fungible).interfaceId, bytes4(0x3edbb4c4));
        assertEq(type(IERC7943NonFungible).interfaceId, bytes4(0xbf1ef5fe));
        assertEq(type(IERC7943MultiToken).interfaceId, bytes4(0x41c4fbad));
        assertTrue(stocks[0].supportsInterface(0x3edbb4c4));
        assertTrue(land.supportsInterface(0xbf1ef5fe));
        assertTrue(flats.supportsInterface(0x41c4fbad));
    }

    // ------------------------------------------------------------ stocks (ERC-20)

    function test_stock_transferBetweenVerified() public {
        vm.prank(alice);
        stocks[0].transfer(bob, 10e18);
        assertEq(stocks[0].balanceOf(bob), 10e18);
    }

    function test_stock_unverifiedCannotReceive() public {
        assertFalse(stocks[0].canTransfer(alice, carol, 1e18));
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IERC7943Fungible.ERC7943CannotReceive.selector, carol));
        stocks[0].transfer(carol, 1e18);
    }

    function test_stock_partialFreeze() public {
        vm.prank(issuer);
        stocks[1].setFrozenTokens(alice, 900e18);
        assertTrue(stocks[1].canTransfer(alice, bob, 100e18));
        assertFalse(stocks[1].canTransfer(alice, bob, 101e18));
        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(IERC7943Fungible.ERC7943InsufficientUnfrozenBalance.selector, alice, 101e18, 100e18)
        );
        stocks[1].transfer(bob, 101e18);
    }

    function test_stock_forcedTransferUnfreezesWhatItMoves() public {
        vm.startPrank(issuer);
        stocks[2].setFrozenTokens(alice, 1_000e18);
        stocks[2].forcedTransfer(alice, bob, 300e18);
        vm.stopPrank();
        assertEq(stocks[2].balanceOf(bob), 300e18);
        assertEq(stocks[2].getFrozenTokens(alice), 700e18);
    }

    function test_stock_blockedWalletCannotSend() public {
        vm.prank(issuer);
        registry.setBlocked(alice, true);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IERC7943Fungible.ERC7943CannotSend.selector, alice));
        stocks[0].transfer(bob, 1e18);
    }

    function test_stock_dividendsStayWithHolderAtPaymentTime() public {
        URWA20 s = stocks[3];
        vm.prank(alice);
        s.transfer(bob, 250e18); // alice 750, bob 250

        _payAs(issuer, address(s), 1_000e6);
        vm.prank(issuer);
        s.payYield(0, 1_000e6); // $1 per share

        vm.prank(bob);
        s.transfer(alice, 250e18); // bob sells after the record date

        assertApproxEqAbs(s.claimableYield(0, alice), 750e6, 1); // floor rounding: never overpays
        assertApproxEqAbs(s.claimableYield(0, bob), 250e6, 1);
        vm.prank(bob);
        s.claimYield(0);
        assertApproxEqAbs(usdc.balanceOf(bob), 250e6, 1);
    }

    // ------------------------------------------------------------ land (ERC-721)

    function test_land_parcelData() public view {
        (uint32 sqft,,) = land.parcels(1);
        assertEq(sqft, Assets.LAND_SQFT);
        assertEq(land.ownerOf(1), alice);
    }

    function test_land_frozenTitleCannotMove_thenCourtOrder() public {
        vm.prank(issuer);
        land.setFrozenTokens(alice, 1, true);
        assertFalse(land.canTransfer(alice, bob, 1));
        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(IERC7943NonFungible.ERC7943InsufficientUnfrozenBalance.selector, alice, 1)
        );
        land.transferFrom(alice, bob, 1);

        vm.prank(issuer);
        land.forcedTransfer(alice, bob, 1);
        assertEq(land.ownerOf(1), bob);
        assertFalse(land.getFrozenTokens(alice, 1));
    }

    // ------------------------------------------------------------ flats (ERC-1155)

    function test_flats_allFortyMinted() public view {
        uint256 total;
        for (uint256 b = 1; b <= Assets.BUILDING_COUNT; ++b) {
            (uint256 n,) = Assets.building(b);
            for (uint256 f = 1; f <= n; ++f) {
                assertEq(flats.balanceOf(alice, Assets.flatId(b, f)), 1);
                ++total;
            }
        }
        assertEq(total, 40);
    }

    function test_flats_rentFollowsTheOwnerOfThatFlat() public {
        uint256 flat = Assets.flatId(2, 3); // building 2, flat 3
        (, uint256 rent) = Assets.building(2);

        _payAs(tenant, address(flats), 10 * rent);
        vm.prank(tenant);
        flats.payYield(flat, rent); // month 1: alice owns it

        vm.prank(alice);
        flats.safeTransferFrom(alice, bob, flat, 1, "");

        vm.prank(tenant);
        flats.payYield(flat, rent); // month 2: bob owns it

        assertEq(flats.claimableYield(flat, alice), rent);
        assertEq(flats.claimableYield(flat, bob), rent);
        // rent for one flat never leaks into another
        assertEq(flats.claimableYield(Assets.flatId(2, 4), alice), 0);
    }

    function test_flats_unverifiedBuyerRejected() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IERC7943MultiToken.ERC7943CannotReceive.selector, carol));
        flats.safeTransferFrom(alice, carol, Assets.flatId(1, 1), 1, "");
    }

    function testFuzz_stock_frozenNeverMovesByHolder(uint256 frozen, uint256 amount) public {
        frozen = bound(frozen, 0, 1_000e18);
        amount = bound(amount, 1, 1_000e18);
        vm.prank(issuer);
        stocks[4].setFrozenTokens(alice, frozen);
        vm.prank(alice);
        if (amount > 1_000e18 - frozen) vm.expectRevert();
        stocks[4].transfer(bob, amount);
        assertGe(stocks[4].balanceOf(alice), frozen);
    }
}
