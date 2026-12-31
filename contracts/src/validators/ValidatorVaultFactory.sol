// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {ValidatorVault} from "./ValidatorVault.sol";

interface IValidatorTreasury {
    function draw(uint256 amount) external;
}

interface IValidatorVaultRegistry {
    function register(address vault) external;
    function deregister(address vault) external;
}

/// @title ValidatorVaultFactory — admits external validators and lends them GEMBA's stake
/// @notice Holds no GMB between transactions: it draws from the ValidatorTreasury exactly what it passes on,
///         and forwards what a closing vault returns straight back to the treasury.
///
///         Roles (all separated):
///           DEFAULT_ADMIN_ROLE — the 2-of-3 GembaMultisig behind a 48 h delay: roles, treasury address,
///                                published terms (docsHash), unpause. It cannot touch a vault's stake.
///           APPROVER_ROLE      — validator-api backend: opens a vault for an applicant it has scored,
///                                with an amount 1 000–10 000 GMB in steps of 500.
///           REWARDER_ROLE      — validator-api backend: pays loyalty bonuses, at most 50 GMB per call.
///           ENFORCER_ROLE      — the 2-of-3 multisig: forces a validator out.
///           GUARDIAN_ROLE      — pause only (stops new vaults and bonuses; never blocks an exit).
contract ValidatorVaultFactory is AccessControl, Pausable, ReentrancyGuard {
    bytes32 public constant APPROVER_ROLE = keccak256("APPROVER_ROLE");
    bytes32 public constant REWARDER_ROLE = keccak256("REWARDER_ROLE");
    bytes32 public constant ENFORCER_ROLE = keccak256("ENFORCER_ROLE");
    bytes32 public constant GUARDIAN_ROLE = keccak256("GUARDIAN_ROLE");

    uint256 public constant MIN_ENTRY = 1_000 ether;
    uint256 public constant MAX_ENTRY = 10_000 ether;
    uint256 public constant ENTRY_STEP = 500 ether;
    uint256 public constant MAX_BONUS_TRANCHE = 50 ether; // valgate §6: +50 GMB per validator per day

    enum VaultState { None, Open, Closed }

    IValidatorVaultRegistry public immutable registry;
    address payable public treasury;
    bytes32 public docsHash;        // hash of the current terms bundle the operator must sign
    string public docsUri;          // where the bundle is published

    mapping(address vault => VaultState) public vaultState;
    mapping(address operator => address vault) public openVaultOf; // operator at approval time
    mapping(bytes32 applicationId => address vault) public vaultOfApplication;
    address[] private _vaults;

    event VaultOpened(address indexed vault, address indexed operator, address payout, uint256 amount, bytes32 indexed applicationId);
    event BonusPaid(address indexed vault, uint256 amount, bytes32 indexed reason);
    event ExitForced(address indexed vault, address indexed by, string reason);
    event ReturnedToTreasury(address indexed vault, uint256 amount);
    event VaultClosed(address indexed vault);
    event TreasurySet(address indexed previousTreasury, address indexed newTreasury);
    event DocsSet(bytes32 indexed docsHash, string docsUri);

    error ZeroAddress();
    error BadEntryAmount(uint256 amount);
    error BonusTooLarge(uint256 amount);
    error ZeroAmount();
    error UnknownVault(address vault);
    error VaultNotOpen(address vault);
    error OperatorHasOpenVault(address operator, address vault);
    error ApplicationUsed(bytes32 applicationId);
    error SenderNotAllowed(address sender);
    error DocsNotPublished();
    error DrawMismatch(uint256 expected, uint256 got);
    error TransferFailed();

    constructor(address admin, address registry_, address payable treasury_) {
        if (admin == address(0) || registry_ == address(0) || treasury_ == address(0)) revert ZeroAddress();
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        registry = IValidatorVaultRegistry(registry_);
        treasury = treasury_;
        emit TreasurySet(address(0), treasury_);
    }

    /// @dev GMB arrives only from the treasury (a draw); a vault returns through returnFromVault().
    receive() external payable {
        if (msg.sender != treasury) revert SenderNotAllowed(msg.sender);
    }

    // ------------------------------------------------------------- APPROVER

    /// @notice Open a vault for an approved applicant and fund it from the treasury.
    /// @param applicationId the backend's id of the scored application (one vault per application)
    function openVault(address operator, address payout, uint256 amount, bytes32 applicationId)
        external onlyRole(APPROVER_ROLE) whenNotPaused nonReentrant returns (address vault)
    {
        if (operator == address(0) || payout == address(0)) revert ZeroAddress();
        if (amount < MIN_ENTRY || amount > MAX_ENTRY || amount % ENTRY_STEP != 0) revert BadEntryAmount(amount);
        if (docsHash == bytes32(0)) revert DocsNotPublished();
        address existing = openVaultOf[operator];
        if (existing != address(0)) revert OperatorHasOpenVault(operator, existing);
        if (vaultOfApplication[applicationId] != address(0)) revert ApplicationUsed(applicationId);

        _drawExactly(amount);
        vault = address(new ValidatorVault{value: amount}(operator, payout));

        vaultState[vault] = VaultState.Open;
        openVaultOf[operator] = vault;
        vaultOfApplication[applicationId] = vault;
        _vaults.push(vault);
        registry.register(vault);
        emit VaultOpened(vault, operator, payout, amount, applicationId);
    }

    // ------------------------------------------------------------- REWARDER

    /// @notice Pay one loyalty-bonus tranche (≤ 50 GMB) into a vault's stake, from the treasury.
    function payBonus(address vault, uint256 amount, bytes32 reason)
        external onlyRole(REWARDER_ROLE) whenNotPaused nonReentrant
    {
        if (amount == 0) revert ZeroAmount();
        if (amount > MAX_BONUS_TRANCHE) revert BonusTooLarge(amount);
        if (vaultState[vault] != VaultState.Open) revert VaultNotOpen(vault);
        _drawExactly(amount);
        ValidatorVault(payable(vault)).addGembaStake{value: amount}();
        emit BonusPaid(vault, amount, reason);
    }

    // ------------------------------------------------------------- ENFORCER

    function forceExit(address vault, string calldata reason) external onlyRole(ENFORCER_ROLE) nonReentrant {
        if (vaultState[vault] != VaultState.Open) revert VaultNotOpen(vault);
        emit ExitForced(vault, msg.sender, reason);
        ValidatorVault(payable(vault)).forceExit(reason);
    }

    // ------------------------------------------------------- vault callbacks

    /// @notice A closing vault returns GEMBA's share; it goes straight on to the treasury.
    function returnFromVault() external payable nonReentrant {
        if (vaultState[msg.sender] == VaultState.None) revert UnknownVault(msg.sender);
        emit ReturnedToTreasury(msg.sender, msg.value);
        if (msg.value > 0) {
            (bool ok,) = treasury.call{value: msg.value}("");
            if (!ok) revert TransferFailed();
        }
    }

    /// @notice A vault reports that it has closed: it leaves the registry and its operator may apply again.
    function onVaultClosed() external nonReentrant {
        if (vaultState[msg.sender] != VaultState.Open) revert VaultNotOpen(msg.sender);
        vaultState[msg.sender] = VaultState.Closed;
        address op = ValidatorVault(payable(msg.sender)).operator();
        if (openVaultOf[op] == msg.sender) delete openVaultOf[op];
        registry.deregister(msg.sender);
        emit VaultClosed(msg.sender);
    }

    // ---------------------------------------------------------------- admin

    function setDocs(bytes32 newDocsHash, string calldata newDocsUri) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (newDocsHash == bytes32(0)) revert DocsNotPublished();
        docsHash = newDocsHash;
        docsUri = newDocsUri;
        emit DocsSet(newDocsHash, newDocsUri);
    }

    function setTreasury(address payable newTreasury) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (newTreasury == address(0)) revert ZeroAddress();
        emit TreasurySet(treasury, newTreasury);
        treasury = newTreasury;
    }

    function pause() external onlyRole(GUARDIAN_ROLE) {
        _pause();
    }

    function unpause() external onlyRole(DEFAULT_ADMIN_ROLE) {
        _unpause();
    }

    // ---------------------------------------------------------------- views

    function vaultCount() external view returns (uint256) {
        return _vaults.length;
    }

    function vaultAt(uint256 i) external view returns (address) {
        return _vaults[i];
    }

    // ------------------------------------------------------------- internal

    function _drawExactly(uint256 amount) private {
        uint256 before = address(this).balance;
        IValidatorTreasury(treasury).draw(amount);
        uint256 got = address(this).balance - before;
        if (got != amount) revert DrawMismatch(amount, got);
    }
}
