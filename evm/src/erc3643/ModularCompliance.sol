// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IdentityRegistry} from "../common/IdentityRegistry.sol";

/// @notice A pluggable transfer rule (T-REX "compliance module").
interface IComplianceModule {
    function name() external pure returns (string memory);
    function moduleCheck(address from, address to, uint256 value, address compliance) external view returns (bool);
}

/// @title ModularCompliance (ERC-3643 compliance contract, simplified)
/// @notice Bound to one token. A transfer passes only if every module approves it. The
///         T-REX lifecycle hooks (`transferred`, `created`, `destroyed`) are kept so stateful
///         modules (holder counts, daily volume) can be added later.
contract ModularCompliance is Ownable {
    address public token;
    IComplianceModule[] private _modules;

    event TokenBound(address token);
    event ModuleAdded(address indexed module);
    event ModuleRemoved(address indexed module);

    error OnlyToken();
    error AlreadyBound();

    constructor(address owner_) Ownable(owner_) {}

    function bindToken(address token_) external onlyOwner {
        if (token != address(0)) revert AlreadyBound();
        token = token_;
        emit TokenBound(token_);
    }

    function addModule(IComplianceModule module) external onlyOwner {
        _modules.push(module);
        emit ModuleAdded(address(module));
    }

    function removeModule(IComplianceModule module) external onlyOwner {
        uint256 n = _modules.length;
        for (uint256 i; i < n; ++i) {
            if (_modules[i] == module) {
                _modules[i] = _modules[n - 1];
                _modules.pop();
                emit ModuleRemoved(address(module));
                return;
            }
        }
    }

    function getModules() external view returns (IComplianceModule[] memory) {
        return _modules;
    }

    function canTransfer(address from, address to, uint256 value) external view returns (bool) {
        uint256 n = _modules.length;
        for (uint256 i; i < n; ++i) {
            if (!_modules[i].moduleCheck(from, to, value, address(this))) return false;
        }
        return true;
    }

    // T-REX lifecycle hooks. Stateless modules ignore them.
    function transferred(address, address, uint256) external view {
        if (msg.sender != token) revert OnlyToken();
    }

    function created(address, uint256) external view {
        if (msg.sender != token) revert OnlyToken();
    }

    function destroyed(address, uint256) external view {
        if (msg.sender != token) revert OnlyToken();
    }
}

/// @notice Blocks receivers from listed jurisdictions (e.g. sanctioned countries, or
///         countries where the offering is not registered).
contract CountryRestrictModule is IComplianceModule, Ownable {
    IdentityRegistry public immutable registry;
    mapping(address compliance => mapping(uint16 country => bool)) public restricted;

    constructor(IdentityRegistry registry_, address owner_) Ownable(owner_) {
        registry = registry_;
    }

    function name() external pure returns (string memory) {
        return "CountryRestrictModule";
    }

    function setRestricted(address compliance, uint16 country, bool value) external onlyOwner {
        restricted[compliance][country] = value;
    }

    function moduleCheck(address, address to, uint256, address compliance) external view returns (bool) {
        if (to == address(0)) return true; // burns
        return !restricted[compliance][registry.countryOf(to)];
    }
}

/// @notice Caps how much one investor may hold, e.g. "no single buyer above 50 sqft" for a
///         fractionalised land parcel, or concentration limits for a fund.
contract MaxBalanceModule is IComplianceModule, Ownable {
    mapping(address compliance => uint256) public maxBalance;
    /// @notice Wallets the cap does not apply to, e.g. the issuer's treasury that holds the
    ///         unsold supply.
    mapping(address compliance => mapping(address wallet => bool)) public exempt;

    constructor(address owner_) Ownable(owner_) {}

    function name() external pure returns (string memory) {
        return "MaxBalanceModule";
    }

    function setMaxBalance(address compliance, uint256 max) external onlyOwner {
        maxBalance[compliance] = max;
    }

    function setExempt(address compliance, address wallet, bool value) external onlyOwner {
        exempt[compliance][wallet] = value;
    }

    function moduleCheck(address, address to, uint256 value, address compliance) external view returns (bool) {
        uint256 max = maxBalance[compliance];
        if (max == 0 || to == address(0) || exempt[compliance][to]) return true;
        address token = ModularCompliance(compliance).token();
        return IERC20(token).balanceOf(to) + value <= max;
    }
}
