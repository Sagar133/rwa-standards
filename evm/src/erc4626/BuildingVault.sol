// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IdentityRegistry} from "../common/IdentityRegistry.sol";

/// @notice ERC-7540 operator interface (ERC-165 id 0xe3bc4e65).
interface IERC7540Operator {
    event OperatorSet(address indexed controller, address indexed operator, bool approved);

    function setOperator(address operator, bool approved) external returns (bool);
    function isOperator(address controller, address operator) external view returns (bool);
}

/// @notice ERC-7540 asynchronous redemption (ERC-165 id 0x620ee8e4).
interface IERC7540Redeem {
    event RedeemRequest(
        address indexed controller, address indexed owner, uint256 indexed requestId, address sender, uint256 shares
    );

    function requestRedeem(uint256 shares, address controller, address owner) external returns (uint256 requestId);
    function pendingRedeemRequest(uint256 requestId, address controller) external view returns (uint256 shares);
    function claimableRedeemRequest(uint256 requestId, address controller) external view returns (uint256 shares);
}

/// @title BuildingVault: one storage building as an ERC-4626 vault with ERC-7540 async exits
/// @notice Investors deposit USDC and receive shares = a pro-rata slice of the whole building
///         (not a specific flat). The manager spends the USDC to acquire the building
///         (`acquire`), keeps the appraisal current (`setPropertyValue`), and tenants' rent
///         is paid straight into the vault (`payRent`). Rent raises `totalAssets`, so the
///         share price rises: yield is native to the standard, no claim step.
///         Property cannot be sold in one block, so redemptions are asynchronous (ERC-7540):
///         request → manager fulfils when cash is available → investor claims.
/// @dev NAV = idle cash − cash reserved for fulfilled redemptions + appraised property value.
///      Shares are KYC-gated on every mint and transfer through the shared IdentityRegistry.
contract BuildingVault is ERC4626, AccessControl, IERC7540Operator, IERC7540Redeem {
    using SafeERC20 for IERC20;
    using Math for uint256;

    bytes32 public constant MANAGER_ROLE = keccak256("MANAGER_ROLE");
    uint256 internal constant REQUEST_ID = 0; // requests are aggregated per controller

    IdentityRegistry public immutable registry;
    uint256 public immutable buildingId;
    uint256 public propertyValue; // in asset units
    uint256 public reservedAssets; // owed to fulfilled, unclaimed redemptions
    uint256 public totalPendingShares;

    mapping(address => uint256) private _pendingShares;
    mapping(address => uint256) private _claimableShares;
    mapping(address => uint256) private _claimableAssets;
    mapping(address controller => mapping(address operator => bool)) private _operators;

    event Acquired(address indexed seller, uint256 amount);
    event PropertyRevalued(uint256 oldValue, uint256 newValue);
    event RentReceived(address indexed payer, uint256 amount);
    event RedeemFulfilled(address indexed controller, uint256 shares, uint256 assets);

    error NotVerified(address account);
    error NotAuthorized();
    error InsufficientCash(uint256 needed, uint256 available);
    error ExceedsRequest(uint256 requested, uint256 available);
    error AsyncOnly();

    constructor(
        IERC20 usdc,
        string memory name_,
        string memory symbol_,
        IdentityRegistry registry_,
        uint256 buildingId_,
        address admin
    ) ERC20(name_, symbol_) ERC4626(usdc) {
        registry = registry_;
        buildingId = buildingId_;
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(MANAGER_ROLE, admin);
    }

    /// @notice ERC-7575: the share token is the vault itself.
    function share() external view returns (address) {
        return address(this);
    }

    // ---------------------------------------------------------------- NAV

    function idleCash() public view returns (uint256) {
        return IERC20(asset()).balanceOf(address(this)) - reservedAssets;
    }

    function totalAssets() public view override returns (uint256) {
        return idleCash() + propertyValue;
    }

    /// @notice Pay the purchase price to the seller. NAV is unchanged: cash becomes property.
    function acquire(address seller, uint256 amount) external onlyRole(MANAGER_ROLE) {
        uint256 cash = idleCash();
        if (amount > cash) revert InsufficientCash(amount, cash);
        propertyValue += amount;
        IERC20(asset()).safeTransfer(seller, amount);
        emit Acquired(seller, amount);
    }

    /// @notice Apply a new independent appraisal.
    function setPropertyValue(uint256 value) external onlyRole(MANAGER_ROLE) {
        emit PropertyRevalued(propertyValue, value);
        propertyValue = value;
    }

    /// @notice Tenants (or the property manager) pay rent here; every share earns it.
    function payRent(uint256 amount) external {
        IERC20(asset()).safeTransferFrom(msg.sender, address(this), amount);
        emit RentReceived(msg.sender, amount);
    }

    // ---------------------------------------------------------------- ERC-7540 operator

    function setOperator(address operator, bool approved) external returns (bool) {
        _operators[msg.sender][operator] = approved;
        emit OperatorSet(msg.sender, operator, approved);
        return true;
    }

    function isOperator(address controller, address operator) public view returns (bool) {
        return _operators[controller][operator];
    }

    // ---------------------------------------------------------------- ERC-7540 async redeem

    function requestRedeem(uint256 shares, address controller, address owner) external returns (uint256) {
        if (owner != msg.sender && !isOperator(owner, msg.sender)) {
            _spendAllowance(owner, msg.sender, shares);
        }
        _transfer(owner, address(this), shares); // shares are locked in the vault
        _pendingShares[controller] += shares;
        totalPendingShares += shares;
        emit RedeemRequest(controller, owner, REQUEST_ID, msg.sender, shares);
        return REQUEST_ID;
    }

    function pendingRedeemRequest(uint256, address controller) external view returns (uint256) {
        return _pendingShares[controller];
    }

    function claimableRedeemRequest(uint256, address controller) external view returns (uint256) {
        return _claimableShares[controller];
    }

    /// @notice Price the request at today's NAV and set the cash aside.
    function fulfillRedeem(address controller, uint256 shares)
        external
        onlyRole(MANAGER_ROLE)
        returns (uint256 assets)
    {
        uint256 pending = _pendingShares[controller];
        if (shares > pending) revert ExceedsRequest(shares, pending);
        assets = convertToAssets(shares);
        uint256 cash = idleCash();
        if (assets > cash) revert InsufficientCash(assets, cash);

        _pendingShares[controller] = pending - shares;
        totalPendingShares -= shares;
        _claimableShares[controller] += shares;
        _claimableAssets[controller] += assets;
        reservedAssets += assets;
        _burn(address(this), shares);
        emit RedeemFulfilled(controller, shares, assets);
    }

    function maxRedeem(address controller) public view override returns (uint256) {
        return _claimableShares[controller];
    }

    function maxWithdraw(address controller) public view override returns (uint256) {
        return _claimableAssets[controller];
    }

    /// @dev ERC-7540: preview functions MUST revert for async flows.
    function previewRedeem(uint256) public pure override returns (uint256) {
        revert AsyncOnly();
    }

    function previewWithdraw(uint256) public pure override returns (uint256) {
        revert AsyncOnly();
    }

    /// @notice Claim a fulfilled redemption by shares.
    function redeem(uint256 shares, address receiver, address controller) public override returns (uint256 assets) {
        _onlyControllerOrOperator(controller);
        uint256 cShares = _claimableShares[controller];
        if (shares > cShares) revert ExceedsRequest(shares, cShares);
        assets = _claimableAssets[controller].mulDiv(shares, cShares, Math.Rounding.Floor);
        _settleClaim(controller, receiver, assets, shares);
    }

    /// @notice Claim a fulfilled redemption by assets.
    function withdraw(uint256 assets, address receiver, address controller) public override returns (uint256 shares) {
        _onlyControllerOrOperator(controller);
        uint256 cAssets = _claimableAssets[controller];
        if (assets > cAssets) revert ExceedsRequest(assets, cAssets);
        shares = _claimableShares[controller].mulDiv(assets, cAssets, Math.Rounding.Ceil);
        _settleClaim(controller, receiver, assets, shares);
    }

    function _settleClaim(address controller, address receiver, uint256 assets, uint256 shares) private {
        _claimableShares[controller] -= shares;
        _claimableAssets[controller] -= assets;
        reservedAssets -= assets;
        IERC20(asset()).safeTransfer(receiver, assets);
        emit Withdraw(msg.sender, receiver, controller, assets, shares);
    }

    function _onlyControllerOrOperator(address controller) private view {
        if (msg.sender != controller && !isOperator(controller, msg.sender)) revert NotAuthorized();
    }

    // ---------------------------------------------------------------- compliance

    function _update(address from, address to, uint256 value) internal override {
        // The vault itself may hold locked shares; everyone else must be verified.
        if (to != address(0) && to != address(this) && !registry.isVerified(to)) revert NotVerified(to);
        if (from != address(0) && from != address(this) && !registry.isVerified(from)) revert NotVerified(from);
        super._update(from, to, value);
    }

    /// @dev Virtual shares/assets make the first-depositor inflation attack uneconomic and
    ///      give 18-decimal shares on a 6-decimal stablecoin.
    function _decimalsOffset() internal pure override returns (uint8) {
        return 12;
    }

    function supportsInterface(bytes4 id) public view override returns (bool) {
        return id == 0xe3bc4e65 // ERC-7540 operator
            || id == 0x620ee8e4 // ERC-7540 async redeem
            || id == 0x2f0a18c5 // ERC-7575
            || super.supportsInterface(id);
    }
}
