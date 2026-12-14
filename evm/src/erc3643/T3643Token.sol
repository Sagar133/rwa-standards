// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";
import {IdentityRegistry} from "../common/IdentityRegistry.sol";
import {YieldDistributor} from "../common/YieldDistributor.sol";
import {ModularCompliance} from "./ModularCompliance.sol";

/// @title T3643Token: ERC-3643 (T-REX) permissioned token, simplified
/// @notice Follows the T-REX token surface: identity registry + modular compliance,
///         agent-only mint/burn, wallet freeze, partial freeze, forced transfer, pause, and
///         wallet recovery. ERC-3643 is ERC-20 only, so:
///         - each stock is one token (18 decimals),
///         - the 100 sqft land plot is a token with 0 decimals and supply 100 (1 = 1 sqft),
///         - each building is a token with 0 decimals and supply = number of flats.
///         Rent/dividends use `payYield(0, amount)`.
/// @dev Simplified on purpose: ONCHAINID claims are replaced by the shared IdentityRegistry,
///      and roles use AccessControl instead of T-REX's AgentRole. As in T-REX, only the
///      *receiver* must be verified; a sender just must not be frozen.
contract T3643Token is ERC20, AccessControl, YieldDistributor {
    bytes32 public constant AGENT_ROLE = keccak256("AGENT_ROLE");

    IdentityRegistry public identityRegistry;
    ModularCompliance public compliance;
    bool public paused;
    uint8 private immutable _decimals;

    mapping(address => bool) private _walletFrozen;
    mapping(address => uint256) private _frozenTokens;
    bool private _bypass;

    event IdentityRegistryAdded(address indexed registry);
    event ComplianceAdded(address indexed compliance);
    event AddressFrozen(address indexed user, bool indexed isFrozen, address indexed owner);
    event TokensFrozen(address indexed user, uint256 amount);
    event TokensUnfrozen(address indexed user, uint256 amount);
    event Paused(address agent);
    event Unpaused(address agent);
    event RecoverySuccess(address indexed lostWallet, address indexed newWallet);

    error TokenPaused();
    error WalletFrozen(address wallet);
    error NotVerified(address wallet);
    error ComplianceFailed(address from, address to, uint256 amount);
    error InsufficientFreeBalance(address wallet, uint256 amount, uint256 free);

    constructor(
        string memory name_,
        string memory symbol_,
        uint8 decimals_,
        IdentityRegistry registry_,
        ModularCompliance compliance_,
        IERC20 yieldToken_,
        address admin
    ) ERC20(name_, symbol_) YieldDistributor(yieldToken_) {
        _decimals = decimals_;
        identityRegistry = registry_;
        compliance = compliance_;
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(AGENT_ROLE, admin);
        emit IdentityRegistryAdded(address(registry_));
        emit ComplianceAdded(address(compliance_));
    }

    function decimals() public view override returns (uint8) {
        return _decimals;
    }

    // ---------------------------------------------------------------- views

    function isFrozen(address wallet) external view returns (bool) {
        return _walletFrozen[wallet];
    }

    function getFrozenTokens(address wallet) external view returns (uint256) {
        return _frozenTokens[wallet];
    }

    /// @notice Dry run of every rule a normal transfer is subject to.
    function canTransfer(address from, address to, uint256 amount) public view returns (bool) {
        if (paused || _walletFrozen[from] || _walletFrozen[to]) return false;
        if (amount > _free(from)) return false;
        if (!identityRegistry.isVerified(to)) return false;
        return compliance.canTransfer(from, to, amount);
    }

    // ---------------------------------------------------------------- agent actions

    function mint(address to, uint256 amount) external onlyRole(AGENT_ROLE) {
        if (!identityRegistry.isVerified(to)) revert NotVerified(to);
        if (!compliance.canTransfer(address(0), to, amount)) revert ComplianceFailed(address(0), to, amount);
        _bypass = true;
        _mint(to, amount);
        _bypass = false;
        compliance.created(to, amount);
    }

    function burn(address from, uint256 amount) external onlyRole(AGENT_ROLE) {
        _unfreezeShortfall(from, amount);
        _bypass = true;
        _burn(from, amount);
        _bypass = false;
        compliance.destroyed(from, amount);
    }

    function pause() external onlyRole(AGENT_ROLE) {
        paused = true;
        emit Paused(msg.sender);
    }

    function unpause() external onlyRole(AGENT_ROLE) {
        paused = false;
        emit Unpaused(msg.sender);
    }

    function setAddressFrozen(address wallet, bool frozen) external onlyRole(AGENT_ROLE) {
        _walletFrozen[wallet] = frozen;
        emit AddressFrozen(wallet, frozen, msg.sender);
    }

    function freezePartialTokens(address wallet, uint256 amount) external onlyRole(AGENT_ROLE) {
        uint256 bal = balanceOf(wallet);
        if (_frozenTokens[wallet] + amount > bal) revert InsufficientFreeBalance(wallet, amount, _free(wallet));
        _frozenTokens[wallet] += amount;
        emit TokensFrozen(wallet, amount);
    }

    function unfreezePartialTokens(address wallet, uint256 amount) external onlyRole(AGENT_ROLE) {
        _frozenTokens[wallet] -= amount;
        emit TokensUnfrozen(wallet, amount);
    }

    /// @notice Agent transfer that ignores freezes and pause but still requires a verified
    ///         receiver, as in T-REX. Frozen tokens that move are unfrozen first.
    function forcedTransfer(address from, address to, uint256 amount) public onlyRole(AGENT_ROLE) returns (bool) {
        if (!identityRegistry.isVerified(to)) revert NotVerified(to);
        _unfreezeShortfall(from, amount);
        _bypass = true;
        _transfer(from, to, amount);
        _bypass = false;
        compliance.transferred(from, to, amount);
        return true;
    }

    /// @notice Investor lost their keys: move everything (and the freeze state) to a new
    ///         verified wallet. In T-REX this also checks both wallets share one ONCHAINID.
    function recoveryAddress(address lostWallet, address newWallet) external onlyRole(AGENT_ROLE) returns (bool) {
        uint256 bal = balanceOf(lostWallet);
        uint256 frozenTokens = _frozenTokens[lostWallet];
        bool walletFrozen = _walletFrozen[lostWallet];
        forcedTransfer(lostWallet, newWallet, bal);
        if (frozenTokens > 0) {
            _frozenTokens[newWallet] += frozenTokens;
            emit TokensFrozen(newWallet, frozenTokens);
        }
        if (walletFrozen) {
            _walletFrozen[newWallet] = true;
            emit AddressFrozen(newWallet, true, msg.sender);
        }
        emit RecoverySuccess(lostWallet, newWallet);
        return true;
    }

    // ---------------------------------------------------------------- hooks

    function _update(address from, address to, uint256 value) internal override {
        if (!_bypass) {
            if (paused) revert TokenPaused();
            if (_walletFrozen[from]) revert WalletFrozen(from);
            if (_walletFrozen[to]) revert WalletFrozen(to);
            uint256 free = _free(from);
            if (value > free) revert InsufficientFreeBalance(from, value, free);
            if (!identityRegistry.isVerified(to)) revert NotVerified(to);
            if (!compliance.canTransfer(from, to, value)) revert ComplianceFailed(from, to, value);
        }
        super._update(from, to, value);
        _yieldOnMove(0, from, to, value);
        if (!_bypass) compliance.transferred(from, to, value);
    }

    function _free(address wallet) private view returns (uint256) {
        uint256 bal = balanceOf(wallet);
        uint256 frozen = _frozenTokens[wallet];
        return bal > frozen ? bal - frozen : 0;
    }

    function _unfreezeShortfall(address from, uint256 amount) private {
        uint256 free = _free(from);
        if (amount > free) {
            uint256 release = amount - free;
            uint256 frozen = _frozenTokens[from];
            if (release > frozen) release = frozen;
            _frozenTokens[from] = frozen - release;
            emit TokensUnfrozen(from, release);
        }
    }

    function _yieldSupply(uint256) internal view override returns (uint256) {
        return totalSupply();
    }

    function _yieldBalance(uint256, address account) internal view override returns (uint256) {
        return balanceOf(account);
    }
}
