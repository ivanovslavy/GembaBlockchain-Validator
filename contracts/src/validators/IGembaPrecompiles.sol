// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

// The subset of the cosmos/evm v0.7.4 precompiles the Validator Vault uses (exact signatures from
//         precompiles/{staking/StakingI.sol, distribution/DistributionI.sol, slashing/ISlashing.sol, bech32}).

address constant STAKING_PRECOMPILE = 0x0000000000000000000000000000000000000800;
address constant DISTRIBUTION_PRECOMPILE = 0x0000000000000000000000000000000000000801;
address constant BECH32_PRECOMPILE = 0x0000000000000000000000000000000000000400;
address constant SLASHING_PRECOMPILE = 0x0000000000000000000000000000000000000806;

struct Description {
    string moniker;
    string identity;
    string website;
    string securityContact;
    string details;
}

struct CommissionRates {
    uint256 rate;          // 18-decimal fraction, e.g. 0.10 = 1e17
    uint256 maxRate;
    uint256 maxChangeRate;
}

struct Coin {
    string denom;
    uint256 amount;
}

interface IStaking {
    function createValidator(
        Description calldata description,
        CommissionRates calldata commissionRates,
        uint256 minSelfDelegation,
        address validatorAddress,
        string memory pubkey,
        uint256 value
    ) external returns (bool success);

    function editValidator(
        Description calldata description,
        address validatorAddress,
        int256 commissionRate,
        int256 minSelfDelegation
    ) external returns (bool success);

    function delegate(address delegatorAddress, string memory validatorAddress, uint256 amount)
        external returns (bool success);

    function undelegate(address delegatorAddress, string memory validatorAddress, uint256 amount)
        external returns (int64 completionTime);

    function delegation(address delegatorAddress, string memory validatorAddress)
        external view returns (uint256 shares, Coin memory balance);
}

interface IDistribution {
    function setWithdrawAddress(address delegatorAddress, string memory withdrawerAddress)
        external returns (bool success);

    function claimRewards(address delegatorAddress, uint32 maxRetrieve) external returns (bool success);

    function withdrawValidatorCommission(string memory validatorAddress) external returns (Coin[] memory amount);
}

interface ISlashing {
    function unjail(address validatorAddress) external returns (bool success);
}

interface IBech32 {
    function hexToBech32(address addr, string memory prefix) external returns (string memory bech32Address);
}
