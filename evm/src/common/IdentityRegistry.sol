// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

/// @title IdentityRegistry
/// @notice Shared KYC/AML allowlist used by every standard in this repo, so the
///         comparison is about the token standard, not the identity layer.
/// @dev ERC-3643 normally uses ONCHAINID claims signed by trusted issuers. This is a
///      deliberately small stand-in: an agent marks a wallet verified with an ISO-3166
///      numeric country code, and can block a wallet (sanctions, lost keys, court order).
contract IdentityRegistry is Ownable {
    struct Identity {
        bool verified;
        bool blocked;
        uint16 country; // ISO-3166 numeric, e.g. 356 = India, 840 = USA
    }

    mapping(address => Identity) private _ids;
    mapping(address => bool) public isAgent;

    event AgentSet(address indexed agent, bool enabled);
    event IdentityRegistered(address indexed wallet, uint16 country);
    event IdentityRemoved(address indexed wallet);
    event Blocked(address indexed wallet, bool blocked);

    error NotAgent();

    modifier onlyAgent() {
        if (!isAgent[msg.sender] && msg.sender != owner()) revert NotAgent();
        _;
    }

    constructor(address owner_) Ownable(owner_) {}

    function setAgent(address agent, bool enabled) external onlyOwner {
        isAgent[agent] = enabled;
        emit AgentSet(agent, enabled);
    }

    function register(address wallet, uint16 country) public onlyAgent {
        _ids[wallet] = Identity({verified: true, blocked: _ids[wallet].blocked, country: country});
        emit IdentityRegistered(wallet, country);
    }

    function registerBatch(address[] calldata wallets, uint16 country) external onlyAgent {
        for (uint256 i; i < wallets.length; ++i) {
            register(wallets[i], country);
        }
    }

    function remove(address wallet) external onlyAgent {
        delete _ids[wallet];
        emit IdentityRemoved(wallet);
    }

    function setBlocked(address wallet, bool blocked) external onlyAgent {
        _ids[wallet].blocked = blocked;
        emit Blocked(wallet, blocked);
    }

    /// @notice A wallet may hold, send and receive regulated assets.
    function isVerified(address wallet) external view returns (bool) {
        Identity memory id = _ids[wallet];
        return id.verified && !id.blocked;
    }

    function countryOf(address wallet) external view returns (uint16) {
        return _ids[wallet].country;
    }
}
