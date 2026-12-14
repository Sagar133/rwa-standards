// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";
import {IERC165} from "@openzeppelin/contracts/utils/introspection/IERC165.sol";
import {IERC7943Fungible} from "./IERC7943.sol";
import {IdentityRegistry} from "../common/IdentityRegistry.sol";
import {YieldDistributor} from "../common/YieldDistributor.sol";

/// @title URWA20: a tokenized stock under ERC-20 + ERC-7943
/// @notice One contract per stock. Fractional shares (18 decimals), KYC-gated transfers,
///         partial freezes, enforcement transfers, and dividends via `payYield(0, amount)`.
/// @dev Single-party permissioned context: the issuer's ENFORCER may bypass `canTransfer`
///      in `forcedTransfer`, so it unfreezes whatever frozen tokens it moves (spec rule).
contract URWA20 is ERC20, AccessControl, YieldDistributor, IERC7943Fungible {
    bytes32 public constant ISSUER_ROLE = keccak256("ISSUER_ROLE");
    bytes32 public constant ENFORCER_ROLE = keccak256("ENFORCER_ROLE");

    IdentityRegistry public immutable registry;
    mapping(address => uint256) private _frozen;
    bool private _enforcing;

    constructor(
        string memory name_,
        string memory symbol_,
        IdentityRegistry registry_,
        IERC20 dividendToken,
        address admin
    ) ERC20(name_, symbol_) YieldDistributor(dividendToken) {
        registry = registry_;
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(ISSUER_ROLE, admin);
        _grantRole(ENFORCER_ROLE, admin);
    }

    // ---------------------------------------------------------------- issuance

    /// @notice Permissioned mint: respects `canReceive` (we choose not to bypass it).
    function mint(address to, uint256 amount) external onlyRole(ISSUER_ROLE) {
        _mint(to, amount);
    }

    /// @notice Permissioned burn (e.g. off-ramp, delisting). May burn frozen tokens; the
    ///         frozen amount is reduced first, as the spec requires.
    function burn(address from, uint256 amount) external onlyRole(ISSUER_ROLE) {
        _releaseFrozen(from, amount);
        _enforcing = true;
        _burn(from, amount);
        _enforcing = false;
    }

    // ---------------------------------------------------------------- ERC-7943

    function canSend(address account) public view returns (bool) {
        return registry.isVerified(account);
    }

    function canReceive(address account) public view returns (bool) {
        return registry.isVerified(account);
    }

    function getFrozenTokens(address account) public view returns (uint256) {
        return _frozen[account];
    }

    function canTransfer(address from, address to, uint256 amount) public view returns (bool) {
        if (!canSend(from) || !canReceive(to)) return false;
        uint256 bal = balanceOf(from);
        // Plain balance shortfalls are the base standard's business, not ours.
        if (amount > bal) return true;
        return amount <= _unfrozen(from, bal);
    }

    function setFrozenTokens(address account, uint256 amount) external onlyRole(ENFORCER_ROLE) returns (bool) {
        _frozen[account] = amount; // overwrite semantics, like approve; may exceed balance
        emit Frozen(account, amount);
        return true;
    }

    function forcedTransfer(address from, address to, uint256 amount) external onlyRole(ENFORCER_ROLE) returns (bool) {
        if (!canReceive(to)) revert ERC7943CannotReceive(to);
        uint256 bal = balanceOf(from);
        if (amount > bal) revert ERC20InsufficientBalance(from, bal, amount);
        _releaseFrozen(from, amount);
        _enforcing = true;
        _transfer(from, to, amount);
        _enforcing = false;
        emit ForcedTransfer(from, to, amount);
        return true;
    }

    // ---------------------------------------------------------------- hooks

    function _update(address from, address to, uint256 value) internal override {
        if (!_enforcing) {
            if (from != address(0) && !canSend(from)) revert ERC7943CannotSend(from);
            if (to != address(0) && !canReceive(to)) revert ERC7943CannotReceive(to);
            if (from != address(0)) {
                uint256 bal = balanceOf(from);
                uint256 unfrozen = _unfrozen(from, bal);
                if (value <= bal && value > unfrozen) {
                    revert ERC7943InsufficientUnfrozenBalance(from, value, unfrozen);
                }
            }
        }
        super._update(from, to, value);
        _yieldOnMove(0, from, to, value);
    }

    function _unfrozen(address account, uint256 bal) private view returns (uint256) {
        uint256 frozen = _frozen[account];
        return bal > frozen ? bal - frozen : 0;
    }

    /// @dev Unfreeze exactly the frozen part of `amount` that is about to leave `from`.
    function _releaseFrozen(address from, uint256 amount) private {
        uint256 bal = balanceOf(from);
        uint256 unfrozen = _unfrozen(from, bal);
        if (amount > unfrozen) {
            uint256 frozen = _frozen[from];
            uint256 release = amount - unfrozen;
            _frozen[from] = frozen > release ? frozen - release : 0;
            emit Frozen(from, _frozen[from]);
        }
    }

    function _yieldSupply(uint256) internal view override returns (uint256) {
        return totalSupply();
    }

    function _yieldBalance(uint256, address account) internal view override returns (uint256) {
        return balanceOf(account);
    }

    function supportsInterface(bytes4 id) public view override(AccessControl, IERC165) returns (bool) {
        return id == type(IERC7943Fungible).interfaceId || id == type(IERC20).interfaceId || super.supportsInterface(id);
    }
}
