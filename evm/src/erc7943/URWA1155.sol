// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

import {ERC1155} from "@openzeppelin/contracts/token/ERC1155/ERC1155.sol";
import {ERC1155Supply} from "@openzeppelin/contracts/token/ERC1155/extensions/ERC1155Supply.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";
import {IERC165} from "@openzeppelin/contracts/utils/introspection/IERC165.sol";
import {IERC7943MultiToken} from "./IERC7943.sol";
import {IdentityRegistry} from "../common/IdentityRegistry.sol";
import {YieldDistributor} from "../common/YieldDistributor.sol";
import {Assets} from "../common/Assets.sol";

/// @title URWA1155: storage-building flats under ERC-1155 + ERC-7943
/// @notice One contract for any number of buildings. Token id = building * 1000 + flat, so every flat
///         keeps its identity (floor, size, tenant) while a whole building is still one
///         contract. Each flat is minted with supply 1 (whole ownership); pass a larger
///         amount to fractionalize a flat. Rent for a flat is paid with
///         `payYield(flatId, amount)` and claimed by whoever held the flat at payment time.
contract URWA1155 is ERC1155Supply, AccessControl, YieldDistributor, IERC7943MultiToken {
    bytes32 public constant ISSUER_ROLE = keccak256("ISSUER_ROLE");
    bytes32 public constant ENFORCER_ROLE = keccak256("ENFORCER_ROLE");

    IdentityRegistry public immutable registry;
    mapping(address => mapping(uint256 => uint256)) private _frozen;
    bool private _enforcing;

    constructor(IdentityRegistry registry_, IERC20 rentToken, address admin, string memory uri_)
        ERC1155(uri_)
        YieldDistributor(rentToken)
    {
        registry = registry_;
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(ISSUER_ROLE, admin);
        _grantRole(ENFORCER_ROLE, admin);
    }

    struct Building {
        string name;
        uint32 flats;
        uint256 monthlyRentPerFlat; // in rent-token base units
    }

    /// @notice Buildings are numbered from 1 in creation order.
    uint256 public buildingCount;
    mapping(uint256 => Building) public buildings;

    event BuildingCreated(uint256 indexed building, string name, uint256 flats, uint256 monthlyRentPerFlat);

    error InvalidFlatCount(uint256 flats);

    /// @notice Register a new building and mint each of its flats to `to`, `unitsPerFlat`
    ///         units each (1 = whole ownership). Flat f of building b has id b * 1000 + f.
    function createBuilding(
        address to,
        string calldata name,
        uint256 flats,
        uint256 monthlyRentPerFlat,
        uint256 unitsPerFlat
    ) external onlyRole(ISSUER_ROLE) returns (uint256 b) {
        if (flats == 0 || flats > 999) revert InvalidFlatCount(flats);
        b = ++buildingCount;
        // forge-lint: disable-next-line(unsafe-typecast)
        buildings[b] = Building(name, uint32(flats), monthlyRentPerFlat);
        uint256[] memory ids = new uint256[](flats);
        uint256[] memory amounts = new uint256[](flats);
        for (uint256 f; f < flats; ++f) {
            ids[f] = Assets.flatId(b, f + 1);
            amounts[f] = unitsPerFlat;
        }
        emit BuildingCreated(b, name, flats, monthlyRentPerFlat);
        _mintBatch(to, ids, amounts, "");
    }

    // ---------------------------------------------------------------- ERC-7943

    function canSend(address account) public view returns (bool) {
        return registry.isVerified(account);
    }

    function canReceive(address account) public view returns (bool) {
        return registry.isVerified(account);
    }

    function getFrozenTokens(address account, uint256 tokenId) public view returns (uint256) {
        return _frozen[account][tokenId];
    }

    function canTransfer(address from, address to, uint256 tokenId, uint256 amount) public view returns (bool) {
        if (!canSend(from) || !canReceive(to)) return false;
        uint256 bal = balanceOf(from, tokenId);
        if (amount > bal) return true;
        return amount <= _unfrozen(from, tokenId, bal);
    }

    function setFrozenTokens(address account, uint256 tokenId, uint256 amount)
        external
        onlyRole(ENFORCER_ROLE)
        returns (bool)
    {
        _frozen[account][tokenId] = amount;
        emit Frozen(account, tokenId, amount);
        return true;
    }

    function forcedTransfer(address from, address to, uint256 tokenId, uint256 amount)
        external
        onlyRole(ENFORCER_ROLE)
        returns (bool)
    {
        if (!canReceive(to)) revert ERC7943CannotReceive(to);
        uint256 bal = balanceOf(from, tokenId);
        if (amount > bal) revert ERC1155InsufficientBalance(from, bal, amount, tokenId);
        uint256 unfrozen = _unfrozen(from, tokenId, bal);
        if (amount > unfrozen) {
            uint256 frozen = _frozen[from][tokenId];
            uint256 release = amount - unfrozen;
            _frozen[from][tokenId] = frozen > release ? frozen - release : 0;
            emit Frozen(from, tokenId, _frozen[from][tokenId]);
        }
        _enforcing = true;
        _safeTransferFrom(from, to, tokenId, amount, "");
        _enforcing = false;
        emit ForcedTransfer(from, to, tokenId, amount);
        return true;
    }

    // ---------------------------------------------------------------- hooks

    function _update(address from, address to, uint256[] memory ids, uint256[] memory values) internal override {
        if (!_enforcing) {
            if (from != address(0) && !canSend(from)) revert ERC7943CannotSend(from);
            if (to != address(0) && !canReceive(to)) revert ERC7943CannotReceive(to);
            if (from != address(0)) {
                for (uint256 i; i < ids.length; ++i) {
                    uint256 bal = balanceOf(from, ids[i]);
                    uint256 unfrozen = _unfrozen(from, ids[i], bal);
                    if (values[i] <= bal && values[i] > unfrozen) {
                        revert ERC7943InsufficientUnfrozenBalance(from, ids[i], values[i], unfrozen);
                    }
                }
            }
        }
        super._update(from, to, ids, values);
        for (uint256 i; i < ids.length; ++i) {
            _yieldOnMove(ids[i], from, to, values[i]);
        }
    }

    function _unfrozen(address account, uint256 id, uint256 bal) private view returns (uint256) {
        uint256 frozen = _frozen[account][id];
        return bal > frozen ? bal - frozen : 0;
    }

    function _yieldSupply(uint256 id) internal view override returns (uint256) {
        return totalSupply(id);
    }

    function _yieldBalance(uint256 id, address account) internal view override returns (uint256) {
        return balanceOf(account, id);
    }

    function supportsInterface(bytes4 id) public view override(ERC1155, AccessControl, IERC165) returns (bool) {
        return id == type(IERC7943MultiToken).interfaceId || super.supportsInterface(id);
    }
}
