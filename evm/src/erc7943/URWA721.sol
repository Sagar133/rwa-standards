// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

import {ERC721} from "@openzeppelin/contracts/token/ERC721/ERC721.sol";
import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";
import {IERC165} from "@openzeppelin/contracts/utils/introspection/IERC165.sol";
import {IERC7943NonFungible} from "./IERC7943.sol";
import {IdentityRegistry} from "../common/IdentityRegistry.sol";

/// @title URWA721: land parcels under ERC-721 + ERC-7943
/// @notice One NFT per legal title. The 100 sqft plot is token 1. Area, survey number and
///         a hash of the title deed live on-chain so the token is tied to one parcel.
contract URWA721 is ERC721, AccessControl, IERC7943NonFungible {
    bytes32 public constant ISSUER_ROLE = keccak256("ISSUER_ROLE");
    bytes32 public constant ENFORCER_ROLE = keccak256("ENFORCER_ROLE");

    struct Parcel {
        uint32 sqft;
        string surveyNumber;
        bytes32 deedHash; // keccak256 of the registered title deed PDF
    }

    IdentityRegistry public immutable registry;
    mapping(uint256 => Parcel) public parcels;
    mapping(address => mapping(uint256 => bool)) private _frozen;
    bool private _enforcing;

    constructor(IdentityRegistry registry_, address admin) ERC721("Tokenized Land Title", "LAND") {
        registry = registry_;
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(ISSUER_ROLE, admin);
        _grantRole(ENFORCER_ROLE, admin);
    }

    /// @notice Highest parcel id handed out by `createParcel`.
    uint256 public parcelCount;

    function mintParcel(address to, uint256 tokenId, Parcel calldata parcel) public onlyRole(ISSUER_ROLE) {
        parcels[tokenId] = parcel;
        _safeMint(to, tokenId);
    }

    /// @notice Mint the next unused parcel id (skipping ids minted explicitly).
    function createParcel(address to, Parcel calldata parcel) external onlyRole(ISSUER_ROLE) returns (uint256 id) {
        id = parcelCount + 1;
        while (_ownerOf(id) != address(0)) ++id;
        parcelCount = id;
        mintParcel(to, id, parcel);
    }

    // ---------------------------------------------------------------- ERC-7943

    function canSend(address account) public view returns (bool) {
        return registry.isVerified(account);
    }

    function canReceive(address account) public view returns (bool) {
        return registry.isVerified(account);
    }

    function getFrozenTokens(address account, uint256 tokenId) public view returns (bool) {
        return _frozen[account][tokenId];
    }

    function canTransfer(address from, address to, uint256 tokenId) public view returns (bool) {
        if (!canSend(from) || !canReceive(to)) return false;
        if (_ownerOf(tokenId) != from) return true; // ownership errors belong to ERC-721
        return !_frozen[from][tokenId];
    }

    function setFrozenTokens(address account, uint256 tokenId, bool frozenStatus)
        external
        onlyRole(ENFORCER_ROLE)
        returns (bool)
    {
        _frozen[account][tokenId] = frozenStatus;
        emit Frozen(account, tokenId, frozenStatus);
        return true;
    }

    /// @notice Court-ordered transfer of title, e.g. inheritance or a lost key.
    function forcedTransfer(address from, address to, uint256 tokenId) external onlyRole(ENFORCER_ROLE) returns (bool) {
        if (!canReceive(to)) revert ERC7943CannotReceive(to);
        if (_frozen[from][tokenId]) {
            _frozen[from][tokenId] = false;
            emit Frozen(from, tokenId, false);
        }
        _enforcing = true;
        _transfer(from, to, tokenId); // reverts if `from` is not the owner
        _enforcing = false;
        emit ForcedTransfer(from, to, tokenId);
        return true;
    }

    // ---------------------------------------------------------------- hooks

    function _update(address to, uint256 tokenId, address auth) internal override returns (address) {
        if (!_enforcing) {
            address from = _ownerOf(tokenId);
            if (from != address(0)) {
                if (!canSend(from)) revert ERC7943CannotSend(from);
                if (_frozen[from][tokenId]) revert ERC7943InsufficientUnfrozenBalance(from, tokenId);
            }
            if (to != address(0) && !canReceive(to)) revert ERC7943CannotReceive(to);
        }
        return super._update(to, tokenId, auth);
    }

    function supportsInterface(bytes4 id) public view override(ERC721, AccessControl, IERC165) returns (bool) {
        return id == type(IERC7943NonFungible).interfaceId || super.supportsInterface(id);
    }
}
