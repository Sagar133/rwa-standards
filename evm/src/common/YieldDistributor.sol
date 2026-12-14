// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

/// @title YieldDistributor
/// @notice Pull-based, O(1) cash-flow distribution: rent for flats, dividends for stocks.
///         Anyone may `payYield(key, amount)`; holders of `key` claim pro rata to the balance
///         they held *when the payment arrived*, even if they have sold since.
/// @dev Classic "magnified dividend per share" accumulator, keyed so one contract can carry
///      several independent cash-flow streams (an ERC-1155 id, an ERC-1400 partition, or 0
///      for a plain ERC-20). The inheriting token MUST call `_yieldOnMove` on every balance
///      change (mint, burn, transfer, forced transfer).
abstract contract YieldDistributor {
    using SafeERC20 for IERC20;

    uint256 private constant MAG = 2 ** 128;

    /// @notice Settlement token for cash flows (a USD stablecoin).
    IERC20 public immutable yieldToken;

    mapping(uint256 key => uint256) public yieldPerUnit; // magnified by MAG
    mapping(uint256 key => mapping(address => int256)) private _corrections;
    mapping(uint256 key => mapping(address => uint256)) public yieldClaimed;
    mapping(uint256 key => uint256) public totalYieldPaid;

    event YieldPaid(uint256 indexed key, address indexed payer, uint256 amount);
    event YieldClaimed(uint256 indexed key, address indexed holder, uint256 amount);

    error NoHolders(uint256 key);

    constructor(IERC20 yieldToken_) {
        yieldToken = yieldToken_;
    }

    function _yieldSupply(uint256 key) internal view virtual returns (uint256);
    function _yieldBalance(uint256 key, address account) internal view virtual returns (uint256);

    /// @notice Pay rent/dividends for `key`. Pulls `amount` of `yieldToken` from the caller.
    function payYield(uint256 key, uint256 amount) public virtual {
        uint256 supply = _yieldSupply(key);
        if (supply == 0) revert NoHolders(key);
        yieldToken.safeTransferFrom(msg.sender, address(this), amount);
        yieldPerUnit[key] += (amount * MAG) / supply;
        totalYieldPaid[key] += amount;
        emit YieldPaid(key, msg.sender, amount);
    }

    function claimableYield(uint256 key, address account) public view returns (uint256) {
        // Products stay below 2^255: yieldPerUnit * balance <= totalPaid * 2^128.
        // forge-lint: disable-next-line(unsafe-typecast)
        int256 accrued = int256(yieldPerUnit[key] * _yieldBalance(key, account)) + _corrections[key][account];
        // forge-lint: disable-next-line(unsafe-typecast)
        return uint256(accrued) / MAG - yieldClaimed[key][account];
    }

    function claimYield(uint256 key) public returns (uint256 amount) {
        amount = claimableYield(key, msg.sender);
        if (amount == 0) return 0;
        yieldClaimed[key][msg.sender] += amount;
        yieldToken.safeTransfer(msg.sender, amount);
        emit YieldClaimed(key, msg.sender, amount);
    }

    /// @dev Keeps already-accrued yield with the seller and starts the buyer at zero.
    function _yieldOnMove(uint256 key, address from, address to, uint256 amount) internal {
        // forge-lint: disable-next-line(unsafe-typecast)
        int256 delta = int256(yieldPerUnit[key] * amount);
        if (from != address(0)) _corrections[key][from] += delta;
        if (to != address(0)) _corrections[key][to] -= delta;
    }
}
