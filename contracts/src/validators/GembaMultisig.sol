// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/// @title GembaMultisig — M-of-N owners + timelock
/// @notice Governs the Validator Vault system (treasury governor, factory admin, registry governor).
///         A call is proposed by an owner, confirmed by `threshold` owners, and can be executed only
///         `delay` seconds after it reached the threshold. Any owner may revoke his confirmation before
///         execution; a proposal that drops below the threshold has to reach it again (and wait again).
///         Owner set, threshold and delay change only through the same process (a call to itself).
contract GembaMultisig is ReentrancyGuard {
    struct Proposal {
        address target;
        uint256 value;
        bytes data;
        uint64 readyAt;      // 0 = below threshold
        bool executed;
        bool cancelled;
        uint8 confirmations;
        uint32 ownersEpoch;  // a change of owners/threshold voids every older proposal
    }

    address[] private _owners;
    mapping(address => bool) public isOwner;
    uint8 public threshold;
    uint64 public delay;
    uint32 public ownersEpoch;

    Proposal[] private _proposals;
    mapping(uint256 id => mapping(address owner => bool)) public confirmed;

    event Proposed(uint256 indexed id, address indexed proposer, address indexed target, uint256 value, bytes data);
    event Confirmed(uint256 indexed id, address indexed owner, uint8 confirmations, uint64 readyAt);
    event Revoked(uint256 indexed id, address indexed owner, uint8 confirmations);
    event Executed(uint256 indexed id, address indexed executor, bytes result);
    event Cancelled(uint256 indexed id, address indexed by);
    event OwnersChanged(address[] owners, uint8 threshold);
    event DelayChanged(uint64 previousDelay, uint64 newDelay);
    event Received(address indexed from, uint256 amount);

    error NotOwner();
    error OnlySelf();
    error BadOwnerSet();
    error BadThreshold();
    error UnknownProposal();
    error AlreadyConfirmed();
    error NotConfirmed();
    error ProposalClosed();
    error NotReady(uint64 readyAt);
    error CallFailed(bytes result);
    error DelayTooLong();
    error StaleProposal();

    uint64 public constant MAX_DELAY = 30 days;

    constructor(address[] memory owners_, uint8 threshold_, uint64 delay_) {
        _setOwners(owners_, threshold_);
        if (delay_ > MAX_DELAY) revert DelayTooLong();
        delay = delay_;
        emit DelayChanged(0, delay_);
    }

    modifier onlyOwner() {
        if (!isOwner[msg.sender]) revert NotOwner();
        _;
    }

    modifier onlySelf() {
        if (msg.sender != address(this)) revert OnlySelf();
        _;
    }

    receive() external payable {
        emit Received(msg.sender, msg.value);
    }

    // ---------------------------------------------------------------- proposals

    function propose(address target, uint256 value, bytes calldata data) external onlyOwner returns (uint256 id) {
        id = _proposals.length;
        _proposals.push(Proposal({target: target, value: value, data: data, readyAt: 0, executed: false, cancelled: false, confirmations: 0, ownersEpoch: ownersEpoch}));
        emit Proposed(id, msg.sender, target, value, data);
        _confirm(id);
    }

    function confirm(uint256 id) external onlyOwner {
        _confirm(id);
    }

    function revoke(uint256 id) external onlyOwner {
        Proposal storage p = _get(id);
        if (p.executed || p.cancelled) revert ProposalClosed();
        if (!confirmed[id][msg.sender]) revert NotConfirmed();
        confirmed[id][msg.sender] = false;
        p.confirmations -= 1;
        if (p.confirmations < threshold) p.readyAt = 0;
        emit Revoked(id, msg.sender, p.confirmations);
    }

    /// @notice Any owner may cancel a pending proposal (a safety valve: cancelling never moves funds).
    function cancel(uint256 id) external onlyOwner {
        Proposal storage p = _get(id);
        if (p.executed || p.cancelled) revert ProposalClosed();
        p.cancelled = true;
        emit Cancelled(id, msg.sender);
    }

    function execute(uint256 id) external onlyOwner nonReentrant returns (bytes memory result) {
        Proposal storage p = _get(id);
        if (p.executed || p.cancelled) revert ProposalClosed();
        if (p.ownersEpoch != ownersEpoch) revert StaleProposal();
        if (p.readyAt == 0 || block.timestamp < p.readyAt) revert NotReady(p.readyAt);
        p.executed = true;
        bool ok;
        (ok, result) = p.target.call{value: p.value}(p.data);
        if (!ok) revert CallFailed(result);
        emit Executed(id, msg.sender, result);
    }

    // --------------------------------------------------- self-administration

    function setOwners(address[] calldata owners_, uint8 threshold_) external onlySelf {
        uint256 n = _owners.length;
        for (uint256 i; i < n; ++i) isOwner[_owners[i]] = false;
        delete _owners;
        _setOwners(owners_, threshold_);
    }

    function setDelay(uint64 delay_) external onlySelf {
        if (delay_ > MAX_DELAY) revert DelayTooLong();
        emit DelayChanged(delay, delay_);
        delay = delay_;
    }

    // ------------------------------------------------------------------ views

    function owners() external view returns (address[] memory) {
        return _owners;
    }

    function proposalCount() external view returns (uint256) {
        return _proposals.length;
    }

    function proposal(uint256 id) external view returns (Proposal memory) {
        if (id >= _proposals.length) revert UnknownProposal();
        return _proposals[id];
    }

    // --------------------------------------------------------------- internal

    function _get(uint256 id) private view returns (Proposal storage) {
        if (id >= _proposals.length) revert UnknownProposal();
        return _proposals[id];
    }

    function _confirm(uint256 id) private {
        Proposal storage p = _get(id);
        if (p.executed || p.cancelled) revert ProposalClosed();
        if (p.ownersEpoch != ownersEpoch) revert StaleProposal();
        if (confirmed[id][msg.sender]) revert AlreadyConfirmed();
        confirmed[id][msg.sender] = true;
        p.confirmations += 1;
        if (p.confirmations >= threshold && p.readyAt == 0) p.readyAt = uint64(block.timestamp) + delay;
        emit Confirmed(id, msg.sender, p.confirmations, p.readyAt);
    }

    function _setOwners(address[] memory owners_, uint8 threshold_) private {
        if (owners_.length == 0 || owners_.length > 20) revert BadOwnerSet();
        if (threshold_ == 0 || threshold_ > owners_.length) revert BadThreshold();
        for (uint256 i; i < owners_.length; ++i) {
            address o = owners_[i];
            if (o == address(0) || isOwner[o]) revert BadOwnerSet();
            isOwner[o] = true;
            _owners.push(o);
        }
        threshold = threshold_;
        ownersEpoch += 1;
        emit OwnersChanged(owners_, threshold_);
    }
}
