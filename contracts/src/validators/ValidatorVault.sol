// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import {SignatureChecker} from "@openzeppelin/contracts/utils/cryptography/SignatureChecker.sol";
import {
    STAKING_PRECOMPILE, DISTRIBUTION_PRECOMPILE, BECH32_PRECOMPILE, SLASHING_PRECOMPILE,
    IStaking, IDistribution, ISlashing, IBech32, Description, CommissionRates, Coin
} from "./IGembaPrecompiles.sol";

interface IValidatorVaultFactory {
    function docsHash() external view returns (bytes32);
    function returnFromVault() external payable;
    function onVaultClosed() external;
}

/// @title ValidatorVault — one external validator, operated by this contract
/// @notice Holds the GMB stake of ONE validator and is that validator's operator (gembad lets a contract
///         registered in the ValidatorVaultRegistry call createValidator/editValidator). Not upgradeable.
///
///         Three kinds of GMB, kept apart:
///           * GEMBA's stake   — comes only from the factory (entry + loyalty bonuses); on exit it goes back to
///                               the factory, which forwards it to the treasury in the same transaction;
///           * the operator's  — sent only by the operator himself; on exit it goes back to him;
///           * rewards         — never enter the vault: the distribution module pays delegation rewards and
///                               the validator commission straight to the operator's payout address.
///         If the validator is slashed, the loss is shared pro rata between the two stakes.
///
///         Rights: the operator manages his validator; the unjailer (a key on his node server) can only
///         unjail; the factory (GEMBA) can only add a bonus and force an exit. Nobody can move the stake
///         anywhere else.
contract ValidatorVault is ReentrancyGuard, EIP712 {
    // ------------------------------------------------------------------ types
    enum Status { Funded, Active, Exiting, Closed }

    // EIP-712: the operator accepts the current terms (GembaChain terms, privacy policy, validator
    // agreement …), identified by their hash, gas-free with his wallet. A new operator must sign too.
    bytes32 private constant ACCEPTANCE_TYPEHASH = keccak256("Acceptance(bytes32 docsHash,address operator)");

    uint256 public constant MIN_SELF_DELEGATION = 1000 ether;  // valgate §5.2 floor (1000 GMB)
    uint64 public constant PAYOUT_CHANGE_DELAY = 3 days;
    uint32 private constant MAX_CLAIM_VALIDATORS = 1;

    // ------------------------------------------------------------------ state
    address public immutable factory;

    Status public status;
    address public operator;
    address public pendingOperator;
    address public unjailer;
    address public payout;
    address public pendingPayout;
    uint64 public pendingPayoutEta;

    uint256 public gembaPrincipal;   // GMB put in by GEMBA (entry + bonuses)
    uint256 public ownPrincipal;     // GMB put in by the operator
    uint256 public ownClaimable;     // operator's share after exit, pulled by him

    bytes32 public acceptedDocsHash; // terms the current operator signed
    int64 public exitCompletionTime; // unix seconds (from the staking module)
    string public validatorAddress;  // own valoper (bech32), set when the validator is created

    // ----------------------------------------------------------------- events
    event ValidatorCreated(string validatorAddress, string moniker, uint256 selfBond, bytes32 docsHash);
    event ValidatorEdited(string moniker, int256 commissionRate);
    event Unjailed(address indexed by);
    event OwnStakeAdded(address indexed operator, uint256 amount, uint256 ownPrincipal);
    event GembaStakeAdded(uint256 amount, uint256 gembaPrincipal);
    event RewardsClaimed(address indexed by, address indexed payout);
    event UnjailerSet(address indexed previousUnjailer, address indexed newUnjailer);
    event PayoutChangeScheduled(address indexed newPayout, uint64 eta);
    event PayoutChangeCancelled(address indexed cancelledPayout);
    event PayoutChanged(address indexed previousPayout, address indexed newPayout);
    event OperatorProposed(address indexed current, address indexed proposed);
    event OperatorAccepted(address indexed previous, address indexed current, bytes32 docsHash);
    event ExitStarted(address indexed by, string reason, uint256 undelegated, int64 completionTime);
    event Reclaimed(uint256 returnedToGemba, uint256 ownShare, uint256 balance);
    event OwnShareWithdrawn(address indexed operator, uint256 amount);

    // ----------------------------------------------------------------- errors
    error NotOperator();
    error NotFactory();
    error NotOperatorOrUnjailer();
    error NotPendingOperator();
    error WrongStatus(Status expected, Status actual);
    error ZeroAddress();
    error ZeroAmount();
    error BadSignature();
    error DocsNotPublished();
    error NoPendingPayout();
    error PayoutNotReady(uint64 eta);
    error PrecompileFailed(string what);
    error UnbondingNotComplete(int64 completionTime);
    error NothingToWithdraw();
    error TransferFailed();
    error EntryBelowMinimum(uint256 amount);
    error DirectTransferNotAccepted();

    // -------------------------------------------------------------- modifiers
    modifier onlyOperator() {
        if (msg.sender != operator) revert NotOperator();
        _;
    }

    modifier onlyFactory() {
        if (msg.sender != factory) revert NotFactory();
        _;
    }

    modifier inStatus(Status s) {
        if (status != s) revert WrongStatus(s, status);
        _;
    }

    // ------------------------------------------------------------ constructor
    /// @param operator_ the approved applicant (his wallet)
    /// @param payout_   where his rewards will be paid
    /// @dev Deployed by the factory with GEMBA's entry stake as msg.value.
    constructor(address operator_, address payout_) payable EIP712("GembaValidatorVault", "1") {
        if (operator_ == address(0) || payout_ == address(0)) revert ZeroAddress();
        if (msg.value < MIN_SELF_DELEGATION) revert EntryBelowMinimum(msg.value);
        factory = msg.sender;
        operator = operator_;
        payout = payout_;
        gembaPrincipal = msg.value;
        status = Status.Funded;
    }

    /// @dev No plain transfers: GMB enters only through the functions below. (Unbonded stake returns from the
    ///      staking module at the chain level, without calling this contract.)
    receive() external payable {
        revert DirectTransferNotAccepted();
    }

    // --------------------------------------------------------- the validator

    /// @notice Create the validator with the whole stake held here. The operator signs (gas-free, EIP-712) that
    ///         he accepts the current terms; `consensusPubkey` is his node's ed25519 key, base64.
    function createValidator(
        Description calldata description,
        CommissionRates calldata commission,
        string calldata consensusPubkey,
        bytes calldata acceptanceSignature
    ) external onlyOperator inStatus(Status.Funded) nonReentrant {
        bytes32 docs = _currentDocs();
        _requireAcceptance(operator, docs, acceptanceSignature);
        acceptedDocsHash = docs;

        // exactly GEMBA's entry stake — never address(this).balance: coins forced in by a chain-level bank send
        // (which no contract can refuse) must not push the self-bond over the valgate maximum and block creation.
        // Such coins stay here and are split at reclaim like the rest.
        uint256 selfBond = gembaPrincipal;
        status = Status.Active;
        string memory valoper = IBech32(BECH32_PRECOMPILE).hexToBech32(address(this), "cosmosvaloper");
        validatorAddress = valoper;

        bool ok = IStaking(STAKING_PRECOMPILE).createValidator(
            description, commission, MIN_SELF_DELEGATION, address(this), consensusPubkey, selfBond
        );
        if (!ok) revert PrecompileFailed("createValidator");
        _setWithdrawAddress(payout);
        emit ValidatorCreated(valoper, description.moniker, selfBond, docs);
    }

    /// @notice Edit name / website / contact / details and the commission rate (-1 = keep).
    function editValidator(Description calldata description, int256 commissionRate)
        external onlyOperator inStatus(Status.Active) nonReentrant
    {
        bool ok = IStaking(STAKING_PRECOMPILE).editValidator(description, address(this), commissionRate, -1);
        if (!ok) revert PrecompileFailed("editValidator");
        emit ValidatorEdited(description.moniker, commissionRate);
    }

    /// @notice Bring the validator back after a downtime jail. The operator or his unjailer key.
    function unjail() external nonReentrant {
        if (msg.sender != operator && msg.sender != unjailer) revert NotOperatorOrUnjailer();
        if (status != Status.Active) revert WrongStatus(Status.Active, status);
        bool ok = ISlashing(SLASHING_PRECOMPILE).unjail(address(this));
        if (!ok) revert PrecompileFailed("unjail");
        emit Unjailed(msg.sender);
    }

    /// @notice The operator adds his own GMB to the stake (the chain allows +50 GMB per validator per day).
    function addOwnStake() external payable onlyOperator inStatus(Status.Active) nonReentrant {
        if (msg.value == 0) revert ZeroAmount();
        ownPrincipal += msg.value;
        _delegate(msg.value);
        emit OwnStakeAdded(msg.sender, msg.value, ownPrincipal);
    }

    /// @notice GEMBA adds a loyalty bonus (through the factory, from the treasury).
    function addGembaStake() external payable onlyFactory inStatus(Status.Active) nonReentrant {
        if (msg.value == 0) revert ZeroAmount();
        gembaPrincipal += msg.value;
        _delegate(msg.value);
        emit GembaStakeAdded(msg.value, gembaPrincipal);
    }

    /// @notice Pay out pending delegation rewards and the validator commission to the payout address.
    ///         Anyone may trigger it; the coins can only go to the payout address.
    function claimRewards() external nonReentrant {
        if (status != Status.Active) revert WrongStatus(Status.Active, status);
        _claimAll();
        emit RewardsClaimed(msg.sender, payout);
    }

    // ------------------------------------------------------- operator settings

    function setUnjailer(address newUnjailer) external onlyOperator {
        emit UnjailerSet(unjailer, newUnjailer);
        unjailer = newUnjailer; // address(0) disables it
    }

    /// @notice Change the payout address: takes effect after PAYOUT_CHANGE_DELAY (protects against a stolen key).
    function schedulePayoutChange(address newPayout) external onlyOperator {
        if (newPayout == address(0)) revert ZeroAddress();
        pendingPayout = newPayout;
        pendingPayoutEta = uint64(block.timestamp) + PAYOUT_CHANGE_DELAY;
        emit PayoutChangeScheduled(newPayout, pendingPayoutEta);
    }

    function cancelPayoutChange() external onlyOperator {
        if (pendingPayout == address(0)) revert NoPendingPayout();
        emit PayoutChangeCancelled(pendingPayout);
        pendingPayout = address(0);
        pendingPayoutEta = 0;
    }

    function applyPayoutChange() external onlyOperator nonReentrant {
        address np = pendingPayout;
        if (np == address(0)) revert NoPendingPayout();
        if (block.timestamp < pendingPayoutEta) revert PayoutNotReady(pendingPayoutEta);
        // pay what is pending to the OLD address first, then switch
        address previous = payout;
        payout = np;
        pendingPayout = address(0);
        pendingPayoutEta = 0;
        emit PayoutChanged(previous, np);
        if (status == Status.Active) {
            _claimAll();             // pending rewards still go to the previous withdraw address
            _setWithdrawAddress(np); // from now on to the new one
        }
    }

    /// @notice Hand the validator to another wallet (2 steps; the new wallet must accept the terms).
    function proposeOperator(address newOperator) external onlyOperator {
        if (newOperator == address(0)) revert ZeroAddress();
        pendingOperator = newOperator;
        emit OperatorProposed(operator, newOperator);
    }

    function acceptOperator(bytes calldata acceptanceSignature) external {
        if (msg.sender != pendingOperator) revert NotPendingOperator();
        bytes32 docs = _currentDocs();
        _requireAcceptance(msg.sender, docs, acceptanceSignature);
        emit OperatorAccepted(operator, msg.sender, docs);
        operator = msg.sender;
        pendingOperator = address(0);
        acceptedDocsHash = docs;
    }

    // -------------------------------------------------------------------- exit

    /// @notice The operator stops being a validator.
    function requestExit() external onlyOperator nonReentrant {
        _exit("operator request");
    }

    /// @notice GEMBA removes the validator (agreement breach, long downtime …), through the factory (ENFORCER).
    function forceExit(string calldata reason) external onlyFactory nonReentrant {
        _exit(reason);
    }

    /// @notice After the unbonding period: split what came back pro rata — GEMBA's share to the factory
    ///         (→ treasury), the operator's share kept for him to withdraw. Anyone may call it.
    function reclaim() external nonReentrant {
        if (status != Status.Exiting) revert WrongStatus(Status.Exiting, status);
        // forge-lint: disable-next-line(unsafe-typecast) — exitCompletionTime > 0 is checked when it is set
        if (block.timestamp < uint256(uint64(exitCompletionTime))) revert UnbondingNotComplete(exitCompletionTime);
        uint256 bal = address(this).balance;
        uint256 total = gembaPrincipal + ownPrincipal;
        uint256 toGemba = total == 0 ? bal : (bal * gembaPrincipal) / total;
        uint256 own = bal - toGemba;

        status = Status.Closed;
        ownClaimable = own;
        emit Reclaimed(toGemba, own, bal);

        if (toGemba > 0) IValidatorVaultFactory(factory).returnFromVault{value: toGemba}();
        IValidatorVaultFactory(factory).onVaultClosed();
    }

    /// @notice The operator withdraws his own share after reclaim.
    function withdrawOwnShare() external onlyOperator nonReentrant {
        uint256 amount = ownClaimable;
        if (amount == 0) revert NothingToWithdraw();
        ownClaimable = 0;
        emit OwnShareWithdrawn(msg.sender, amount);
        (bool ok,) = payable(msg.sender).call{value: amount}("");
        if (!ok) revert TransferFailed();
    }

    // ------------------------------------------------------------------ views

    /// @notice The EIP-712 digest the operator signs to accept `docs`.
    function acceptanceDigest(address signer, bytes32 docs) public view returns (bytes32) {
        return _hashTypedDataV4(keccak256(abi.encode(ACCEPTANCE_TYPEHASH, docs, signer)));
    }

    /// @notice Current delegation of this vault to its own validator (agmb).
    function currentStake() public view returns (uint256) {
        if (bytes(validatorAddress).length == 0) return 0;
        (, Coin memory bal) = IStaking(STAKING_PRECOMPILE).delegation(address(this), validatorAddress);
        return bal.amount;
    }

    // --------------------------------------------------------------- internal

    function _exit(string memory reason) private {
        if (status == Status.Funded) {
            // never became a validator: everything is still here — close at once
            status = Status.Exiting;
            exitCompletionTime = int64(uint64(block.timestamp));
            emit ExitStarted(msg.sender, reason, 0, exitCompletionTime);
            return;
        }
        if (status != Status.Active) revert WrongStatus(Status.Active, status);
        // pending rewards: the staking module pays them to the withdraw address (payout) on undelegate;
        // the commission is withdrawn here so nothing earned stays behind
        status = Status.Exiting;
        _withdrawCommission();
        uint256 stake = currentStake();
        int64 completion = int64(uint64(block.timestamp));
        if (stake > 0) {
            completion = IStaking(STAKING_PRECOMPILE).undelegate(address(this), validatorAddress, stake);
            if (completion <= 0) revert PrecompileFailed("undelegate");
        }
        exitCompletionTime = completion;
        emit ExitStarted(msg.sender, reason, stake, completion);
    }

    function _delegate(uint256 amount) private {
        bool ok = IStaking(STAKING_PRECOMPILE).delegate(address(this), validatorAddress, amount);
        if (!ok) revert PrecompileFailed("delegate");
    }

    function _claimAll() private {
        // delegation rewards → withdraw address (payout)
        bool ok = IDistribution(DISTRIBUTION_PRECOMPILE).claimRewards(address(this), MAX_CLAIM_VALIDATORS);
        if (!ok) revert PrecompileFailed("claimRewards");
        _withdrawCommission();
    }

    /// @dev validator commission → withdraw address (payout); the module errors when there is none, which is fine
    function _withdrawCommission() private {
        try IDistribution(DISTRIBUTION_PRECOMPILE).withdrawValidatorCommission(validatorAddress) returns (Coin[] memory) {}
        catch {}
    }

    function _setWithdrawAddress(address to) private {
        string memory bech = IBech32(BECH32_PRECOMPILE).hexToBech32(to, "cosmos");
        bool ok = IDistribution(DISTRIBUTION_PRECOMPILE).setWithdrawAddress(address(this), bech);
        if (!ok) revert PrecompileFailed("setWithdrawAddress");
    }

    function _currentDocs() private view returns (bytes32 docs) {
        docs = IValidatorVaultFactory(factory).docsHash();
        if (docs == bytes32(0)) revert DocsNotPublished();
    }

    function _requireAcceptance(address signer, bytes32 docs, bytes calldata sig) private view {
        if (!SignatureChecker.isValidSignatureNow(signer, acceptanceDigest(signer, docs), sig)) revert BadSignature();
    }
}
