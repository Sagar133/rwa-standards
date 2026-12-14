// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

import {Base} from "./Base.t.sol";
import {SecurityToken1400} from "../src/erc1400/SecurityToken1400.sol";
import {Assets} from "../src/common/Assets.sol";

contract ERC1400Test is Base {
    SecurityToken1400 internal token;

    bytes32 internal constant AAPL = "STOCK:tAAPL";
    bytes32 internal constant LAND = "LAND:L1";
    bytes32 internal constant B1 = "BLDG:B1";

    bytes32[5] internal stockParts =
        [bytes32("STOCK:tAAPL"), "STOCK:tMSFT", "STOCK:tNVDA", "STOCK:tTSLA", "STOCK:tAMZN"];
    bytes32[5] internal bldgParts = [bytes32("BLDG:B1"), "BLDG:B2", "BLDG:B3", "BLDG:B4", "BLDG:B5"];

    function setUp() public override {
        super.setUp();
        vm.startPrank(issuer);
        token = new SecurityToken1400("RWA Portfolio", "RWAP", registry, usdc, issuer);
        for (uint256 i; i < 5; ++i) {
            token.issueByPartition(stockParts[i], alice, 1_000e18, "");
            (uint256 flats,) = Assets.building(i + 1);
            token.issueByPartition(bldgParts[i], alice, flats * 1e18, "");
        }
        token.issueByPartition(LAND, alice, Assets.LAND_SQFT * 1e18, "");
        token.setDocument("PROSPECTUS", "ipfs://prospectus.pdf", keccak256("prospectus"));
        vm.stopPrank();
    }

    function test_partitionsAreSeparateLedgers() public view {
        assertEq(token.partitionsOf(alice).length, 11);
        assertEq(token.balanceOfByPartition(AAPL, alice), 1_000e18);
        assertEq(token.balanceOfByPartition(LAND, alice), 100e18);
        // balanceOf mixes shares, sqft and flats: why we never expose plain transfer()
        assertEq(token.balanceOf(alice), 5 * 1_000e18 + 40e18 + 100e18);
    }

    function test_transferByPartition() public {
        vm.prank(alice);
        token.transferByPartition(LAND, bob, 25e18, "");
        assertEq(token.balanceOfByPartition(LAND, bob), 25e18);
        assertEq(token.balanceOfByPartition(AAPL, bob), 0);
    }

    function test_canTransferStatusCodes() public view {
        (bytes1 ok,,) = token.canTransferByPartition(alice, bob, AAPL, 1e18, "");
        (bytes1 badReceiver,,) = token.canTransferByPartition(alice, carol, AAPL, 1e18, "");
        (bytes1 noFunds,,) = token.canTransferByPartition(bob, alice, AAPL, 1e18, "");
        assertEq(ok, bytes1(0x51));
        assertEq(badReceiver, bytes1(0x57));
        assertEq(noFunds, bytes1(0x52));
    }

    function test_operatorByPartition() public {
        address broker = makeAddr("broker");
        vm.prank(alice);
        token.authorizeOperatorByPartition(AAPL, broker);
        vm.prank(broker);
        token.operatorTransferByPartition(AAPL, alice, bob, 1e18, "", "");
        assertEq(token.balanceOfByPartition(AAPL, bob), 1e18);

        vm.prank(broker);
        vm.expectRevert(
            abi.encodeWithSelector(
                SecurityToken1400.TransferRejected.selector, bytes1(0x58), bytes32("not an operator")
            )
        );
        token.operatorTransferByPartition(LAND, alice, bob, 1e18, "", "");
    }

    function test_controllerTransfer_evenToUnverifiedEscrow() public {
        vm.prank(issuer);
        token.controllerTransferByPartition(B1, alice, carol, 1e18, "", "court order 123");
        assertEq(token.balanceOfByPartition(B1, carol), 1e18);
    }

    function test_documents() public view {
        (string memory uri, bytes32 h,) = token.getDocument("PROSPECTUS");
        assertEq(uri, "ipfs://prospectus.pdf");
        assertEq(h, keccak256("prospectus"));
    }

    function test_rentPerBuildingPartition() public {
        (uint256 n, uint256 rent) = Assets.building(1); // 4 flats, 400 each
        vm.prank(alice);
        token.transferByPartition(B1, bob, 1e18, ""); // bob owns 1 of 4 flats' worth

        _payAs(tenant, address(token), n * rent);
        vm.prank(tenant);
        token.payYield(uint256(B1), n * rent);

        assertApproxEqAbs(token.claimableYield(uint256(B1), bob), rent, 1);
        assertApproxEqAbs(token.claimableYield(uint256(B1), alice), 3 * rent, 1);
        assertEq(token.claimableYield(uint256(AAPL), alice), 0);
    }

    function test_partitionListShrinksWhenEmptied() public {
        vm.prank(alice);
        token.transferByPartition(LAND, bob, 100e18, "");
        assertEq(token.partitionsOf(alice).length, 10);
        assertEq(token.partitionsOf(bob).length, 1);
    }
}
