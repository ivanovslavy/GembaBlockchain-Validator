// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title ValidatorVaultRegistry
/// @notice The list the GembaBlockchain node consults before it lets a CONTRACT create or edit a validator.
///         gembad's staking precompile (patch `gembad-vault-registry.patch`) reads storage SLOT 0 of THIS
///         contract — `isVault[caller]` — directly from the EVM state. Therefore:
///           * `isVault` MUST stay the first state variable (slot 0). Never reorder, never inherit storage.
///           * this contract is deployed by a dedicated key's first transaction (nonce 0), so its address is
///             fixed and identical on every chain; the node binary hard-codes it.
///         Only the vault factory registers / deregisters vaults. The governor (a 2-of-3 multisig behind a
///         timelock) chooses the factory and can deregister a vault in an emergency. No upgrade, no proxy.
contract ValidatorVaultRegistry {
    /// @dev SLOT 0 — read by the node. DO NOT MOVE.
    mapping(address vault => bool registered) public isVault;

    address public governor;
    address public pendingGovernor;
    address public factory;

    event FactorySet(address indexed previousFactory, address indexed newFactory);
    event VaultRegistered(address indexed vault);
    event VaultDeregistered(address indexed vault, address indexed by);
    event GovernorProposed(address indexed current, address indexed proposed);
    event GovernorAccepted(address indexed previous, address indexed current);

    error NotGovernor();
    error NotPendingGovernor();
    error NotFactory();
    error NotFactoryOrGovernor();
    error ZeroAddress();
    error AlreadyRegistered();
    error NotRegistered();

    constructor(address initialGovernor) {
        if (initialGovernor == address(0)) revert ZeroAddress();
        governor = initialGovernor;
        emit GovernorAccepted(address(0), initialGovernor);
    }

    modifier onlyGovernor() {
        if (msg.sender != governor) revert NotGovernor();
        _;
    }

    /// @notice Choose the factory allowed to register vaults (governor = multisig + timelock).
    function setFactory(address newFactory) external onlyGovernor {
        if (newFactory == address(0)) revert ZeroAddress();
        emit FactorySet(factory, newFactory);
        factory = newFactory;
    }

    function register(address vault) external {
        if (msg.sender != factory) revert NotFactory();
        if (vault == address(0)) revert ZeroAddress();
        if (isVault[vault]) revert AlreadyRegistered();
        isVault[vault] = true;
        emit VaultRegistered(vault);
    }

    /// @notice Remove a vault (factory: when it closes; governor: emergency). A deregistered vault can no
    ///         longer create or edit a validator; delegate/undelegate/unjail never depended on the registry.
    function deregister(address vault) external {
        if (msg.sender != factory && msg.sender != governor) revert NotFactoryOrGovernor();
        if (!isVault[vault]) revert NotRegistered();
        isVault[vault] = false;
        emit VaultDeregistered(vault, msg.sender);
    }

    function proposeGovernor(address proposed) external onlyGovernor {
        if (proposed == address(0)) revert ZeroAddress();
        pendingGovernor = proposed;
        emit GovernorProposed(governor, proposed);
    }

    function acceptGovernor() external {
        if (msg.sender != pendingGovernor) revert NotPendingGovernor();
        emit GovernorAccepted(governor, msg.sender);
        governor = msg.sender;
        pendingGovernor = address(0);
    }
}
