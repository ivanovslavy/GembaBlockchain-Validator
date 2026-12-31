// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ValidatorVault} from "../../src/validators/ValidatorVault.sol";
import {STAKING_PRECOMPILE, IStaking, Description, CommissionRates} from "../../src/validators/IGembaPrecompiles.sol";

/// @notice Devnet-only helpers for the Validator Vault E2E (security/devnet/vault-e2e). Never deployed live.

/// An operator that is a contract (ERC-1271), used to prove that a revert AFTER the precompile's
/// createValidator rolls the validator back — in the same frame and in a nested, caught frame.
contract RevertingOperator {
    ValidatorVault public vault;

    function setVault(ValidatorVault v) external { vault = v; }

    function isValidSignature(bytes32, bytes memory) external pure returns (bytes4) {
        return 0x1626ba7e;
    }

    /// whole tx reverts after createValidator
    function createThenRevert(Description calldata d, CommissionRates calldata c, string calldata pk) external {
        vault.createValidator(d, c, pk, hex"00");
        revert("boom after createValidator");
    }

    /// inner frame creates then reverts; the outer tx succeeds
    function createInCaughtFrame(Description calldata d, CommissionRates calldata c, string calldata pk) external returns (bool innerOk) {
        try this.inner(d, c, pk) { innerOk = true; } catch { innerOk = false; }
    }

    function inner(Description calldata d, CommissionRates calldata c, string calldata pk) external {
        require(msg.sender == address(this), "self");
        vault.createValidator(d, c, pk, hex"00");
        revert("inner boom");
    }

    function create(Description calldata d, CommissionRates calldata c, string calldata pk) external {
        vault.createValidator(d, c, pk, hex"00");
    }

    receive() external payable {}
}

/// An unregistered contract calling the staking precompile directly — must be refused.
contract DirectCreateProbe {
    function tryCreate(Description calldata d, CommissionRates calldata c, string calldata pk) external payable returns (bool) {
        return IStaking(STAKING_PRECOMPILE).createValidator(d, c, 1000 ether, address(this), pk, msg.value);
    }
    receive() external payable {}
}
