// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";
import {IdentityRegistry} from "../common/IdentityRegistry.sol";
import {YieldDistributor} from "../common/YieldDistributor.sol";

/// @title SecurityToken1400: ERC-1400 security token with partitions (draft standard)
/// @notice ERC-1400 is a family: ERC-1410 (partitions), ERC-1594 (issuance and transfer
///         checks), ERC-1643 (documents) and ERC-1644 (controller). Here the whole portfolio
///         is ONE token and every asset is a partition:
///           "STOCK:tAAPL" ... "STOCK:tAMZN"   shares
///           "LAND:L1"                          1e18 units = 1 sqft (100 sqft in total)
///           "BLDG:B1" ... "BLDG:B5"            1e18 units = 1 flat
///         Rent/dividends use `payYield(uint256(partition), amount)`.
/// @dev Two limitations show up immediately and are discussed in the docs:
///      1. One `decimals` for every partition, so land and flats need scaling.
///      2. `balanceOf` sums unrelated assets. We do not offer ERC-20 `transfer` at all;
///         every move must name a partition.
///      Status codes follow ERC-1066 (0x51 = transfer OK).
contract SecurityToken1400 is AccessControl, YieldDistributor {
    bytes32 public constant ISSUER_ROLE = keccak256("ISSUER_ROLE");
    bytes32 public constant CONTROLLER_ROLE = keccak256("CONTROLLER_ROLE");

    bytes1 internal constant ESC_FAILURE = 0x50;
    bytes1 internal constant ESC_SUCCESS = 0x51;
    bytes1 internal constant ESC_INSUFFICIENT_BALANCE = 0x52;
    bytes1 internal constant ESC_INVALID_SENDER = 0x56;
    bytes1 internal constant ESC_INVALID_RECEIVER = 0x57;
    bytes1 internal constant ESC_INVALID_OPERATOR = 0x58;

    struct Doc {
        string uri;
        bytes32 docHash;
        uint256 lastModified;
    }

    string public name;
    string public symbol;
    uint8 public constant decimals = 18;
    IdentityRegistry public immutable registry;
    bool public isIssuable = true;
    bool public isControllable = true;

    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(bytes32 => uint256) public totalSupplyByPartition;
    mapping(bytes32 => mapping(address => uint256)) private _balByPartition;
    mapping(address => bytes32[]) private _partitionsOf;
    mapping(address => mapping(bytes32 => uint256)) private _partitionIndex; // 1-based
    mapping(address => mapping(address => bool)) private _operator;
    mapping(bytes32 => mapping(address => mapping(address => bool))) private _partitionOperator;

    mapping(bytes32 => Doc) private _docs;
    bytes32[] private _docNames;

    // ERC-1410
    event TransferByPartition(
        bytes32 indexed fromPartition,
        address operator,
        address indexed from,
        address indexed to,
        uint256 value,
        bytes data,
        bytes operatorData
    );
    event AuthorizedOperator(address indexed operator, address indexed tokenHolder);
    event RevokedOperator(address indexed operator, address indexed tokenHolder);
    event AuthorizedOperatorByPartition(
        bytes32 indexed partition, address indexed operator, address indexed tokenHolder
    );
    event RevokedOperatorByPartition(bytes32 indexed partition, address indexed operator, address indexed tokenHolder);
    // ERC-1594 / ERC-1410 issuance
    event IssuedByPartition(
        bytes32 indexed partition,
        address indexed operator,
        address indexed to,
        uint256 amount,
        bytes data,
        bytes operatorData
    );
    event RedeemedByPartition(
        bytes32 indexed partition, address indexed operator, address indexed from, uint256 amount, bytes operatorData
    );
    event IssuanceFinalized();
    // ERC-1643
    event DocumentUpdated(bytes32 indexed name, string uri, bytes32 documentHash);
    event DocumentRemoved(bytes32 indexed name, string uri, bytes32 documentHash);
    // ERC-1644
    event ControllerTransfer(
        address controller, address indexed from, address indexed to, uint256 value, bytes data, bytes operatorData
    );
    event ControllerRedemption(
        address controller, address indexed tokenHolder, uint256 value, bytes data, bytes operatorData
    );
    event FinalizedControllerFeature();

    error TransferRejected(bytes1 code, bytes32 reason);
    error NotIssuable();
    error NotControllable();

    constructor(
        string memory name_,
        string memory symbol_,
        IdentityRegistry registry_,
        IERC20 yieldToken_,
        address admin
    ) YieldDistributor(yieldToken_) {
        name = name_;
        symbol = symbol_;
        registry = registry_;
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(ISSUER_ROLE, admin);
        _grantRole(CONTROLLER_ROLE, admin);
    }

    // ---------------------------------------------------------------- ERC-1410 views

    function balanceOfByPartition(bytes32 partition, address holder) external view returns (uint256) {
        return _balByPartition[partition][holder];
    }

    function partitionsOf(address holder) external view returns (bytes32[] memory) {
        return _partitionsOf[holder];
    }

    function isOperator(address operator, address holder) public view returns (bool) {
        return operator == holder || _operator[holder][operator];
    }

    function isOperatorForPartition(bytes32 partition, address operator, address holder) public view returns (bool) {
        return isOperator(operator, holder) || _partitionOperator[partition][holder][operator];
    }

    /// @notice ERC-1410/1594 pre-flight check. Returns (ERC-1066 code, reason, destination partition).
    function canTransferByPartition(address from, address to, bytes32 partition, uint256 value, bytes calldata)
        public
        view
        returns (bytes1, bytes32, bytes32)
    {
        if (!registry.isVerified(from)) return (ESC_INVALID_SENDER, "sender not verified", partition);
        if (!registry.isVerified(to)) return (ESC_INVALID_RECEIVER, "receiver not verified", partition);
        if (_balByPartition[partition][from] < value) {
            return (ESC_INSUFFICIENT_BALANCE, "insufficient balance", partition);
        }
        return (ESC_SUCCESS, bytes32(0), partition);
    }

    // ---------------------------------------------------------------- ERC-1410 transfers

    function transferByPartition(bytes32 partition, address to, uint256 value, bytes calldata data)
        external
        returns (bytes32)
    {
        _checked(msg.sender, to, partition, value, data);
        _move(partition, msg.sender, msg.sender, to, value, data, "");
        return partition;
    }

    function operatorTransferByPartition(
        bytes32 partition,
        address from,
        address to,
        uint256 value,
        bytes calldata data,
        bytes calldata operatorData
    ) external returns (bytes32) {
        if (!isOperatorForPartition(partition, msg.sender, from)) {
            revert TransferRejected(ESC_INVALID_OPERATOR, "not an operator");
        }
        _checked(from, to, partition, value, data);
        _move(partition, msg.sender, from, to, value, data, operatorData);
        return partition;
    }

    function authorizeOperator(address operator) external {
        _operator[msg.sender][operator] = true;
        emit AuthorizedOperator(operator, msg.sender);
    }

    function revokeOperator(address operator) external {
        _operator[msg.sender][operator] = false;
        emit RevokedOperator(operator, msg.sender);
    }

    function authorizeOperatorByPartition(bytes32 partition, address operator) external {
        _partitionOperator[partition][msg.sender][operator] = true;
        emit AuthorizedOperatorByPartition(partition, operator, msg.sender);
    }

    function revokeOperatorByPartition(bytes32 partition, address operator) external {
        _partitionOperator[partition][msg.sender][operator] = false;
        emit RevokedOperatorByPartition(partition, operator, msg.sender);
    }

    // ---------------------------------------------------------------- issuance (ERC-1594 by partition)

    function issueByPartition(bytes32 partition, address to, uint256 value, bytes calldata data)
        external
        onlyRole(ISSUER_ROLE)
    {
        if (!isIssuable) revert NotIssuable();
        if (!registry.isVerified(to)) revert TransferRejected(ESC_INVALID_RECEIVER, "receiver not verified");
        _move(partition, msg.sender, address(0), to, value, data, "");
        emit IssuedByPartition(partition, msg.sender, to, value, data, "");
    }

    function redeemByPartition(bytes32 partition, uint256 value, bytes calldata data) external {
        if (_balByPartition[partition][msg.sender] < value) {
            revert TransferRejected(ESC_INSUFFICIENT_BALANCE, "insufficient balance");
        }
        _move(partition, msg.sender, msg.sender, address(0), value, data, "");
        emit RedeemedByPartition(partition, msg.sender, msg.sender, value, data);
    }

    function finalizeIssuance() external onlyRole(DEFAULT_ADMIN_ROLE) {
        isIssuable = false;
        emit IssuanceFinalized();
    }

    // ---------------------------------------------------------------- ERC-1644 controller

    /// @notice Regulator/court transfer. ERC-1644 is not partition-aware, so this version
    ///         takes the partition explicitly (common practice in ERC-1400 implementations).
    function controllerTransferByPartition(
        bytes32 partition,
        address from,
        address to,
        uint256 value,
        bytes calldata data,
        bytes calldata operatorData
    ) external onlyRole(CONTROLLER_ROLE) {
        if (!isControllable) revert NotControllable();
        if (_balByPartition[partition][from] < value) {
            revert TransferRejected(ESC_INSUFFICIENT_BALANCE, "insufficient balance");
        }
        _move(partition, msg.sender, from, to, value, data, operatorData);
        emit ControllerTransfer(msg.sender, from, to, value, data, operatorData);
    }

    function controllerRedeemByPartition(
        bytes32 partition,
        address holder,
        uint256 value,
        bytes calldata data,
        bytes calldata operatorData
    ) external onlyRole(CONTROLLER_ROLE) {
        if (!isControllable) revert NotControllable();
        _move(partition, msg.sender, holder, address(0), value, data, operatorData);
        emit ControllerRedemption(msg.sender, holder, value, data, operatorData);
    }

    function finalizeControllable() external onlyRole(DEFAULT_ADMIN_ROLE) {
        isControllable = false;
        emit FinalizedControllerFeature();
    }

    // ---------------------------------------------------------------- ERC-1643 documents

    function setDocument(bytes32 docName, string calldata uri, bytes32 docHash) external onlyRole(ISSUER_ROLE) {
        if (_docs[docName].lastModified == 0) _docNames.push(docName);
        _docs[docName] = Doc(uri, docHash, block.timestamp);
        emit DocumentUpdated(docName, uri, docHash);
    }

    function removeDocument(bytes32 docName) external onlyRole(ISSUER_ROLE) {
        Doc memory d = _docs[docName];
        delete _docs[docName];
        for (uint256 i; i < _docNames.length; ++i) {
            if (_docNames[i] == docName) {
                _docNames[i] = _docNames[_docNames.length - 1];
                _docNames.pop();
                break;
            }
        }
        emit DocumentRemoved(docName, d.uri, d.docHash);
    }

    function getDocument(bytes32 docName) external view returns (string memory, bytes32, uint256) {
        Doc memory d = _docs[docName];
        return (d.uri, d.docHash, d.lastModified);
    }

    function getAllDocuments() external view returns (bytes32[] memory) {
        return _docNames;
    }

    // ---------------------------------------------------------------- internals

    function _checked(address from, address to, bytes32 partition, uint256 value, bytes calldata data) private view {
        (bytes1 code, bytes32 reason,) = canTransferByPartition(from, to, partition, value, data);
        if (code != ESC_SUCCESS) revert TransferRejected(code, reason);
    }

    function _move(
        bytes32 partition,
        address operator,
        address from,
        address to,
        uint256 value,
        bytes memory data,
        bytes memory operatorData
    ) private {
        if (from != address(0)) {
            _balByPartition[partition][from] -= value; // reverts on underflow
            balanceOf[from] -= value;
            if (_balByPartition[partition][from] == 0) _dropPartition(from, partition);
        } else {
            totalSupply += value;
            totalSupplyByPartition[partition] += value;
        }
        if (to != address(0)) {
            if (_balByPartition[partition][to] == 0 && value > 0) _addPartition(to, partition);
            _balByPartition[partition][to] += value;
            balanceOf[to] += value;
        } else {
            totalSupply -= value;
            totalSupplyByPartition[partition] -= value;
        }
        _yieldOnMove(uint256(partition), from, to, value);
        emit TransferByPartition(partition, operator, from, to, value, data, operatorData);
    }

    function _addPartition(address holder, bytes32 partition) private {
        _partitionsOf[holder].push(partition);
        _partitionIndex[holder][partition] = _partitionsOf[holder].length;
    }

    function _dropPartition(address holder, bytes32 partition) private {
        uint256 idx = _partitionIndex[holder][partition];
        bytes32[] storage list = _partitionsOf[holder];
        bytes32 last = list[list.length - 1];
        list[idx - 1] = last;
        _partitionIndex[holder][last] = idx;
        list.pop();
        delete _partitionIndex[holder][partition];
    }

    function _yieldSupply(uint256 key) internal view override returns (uint256) {
        return totalSupplyByPartition[bytes32(key)];
    }

    function _yieldBalance(uint256 key, address account) internal view override returns (uint256) {
        return _balByPartition[bytes32(key)][account];
    }
}
