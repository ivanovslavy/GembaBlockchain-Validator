// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/// @title ValidatorTreasury — the GMB that GEMBA lends to external validators
/// @notice One job: hold GMB and hand it to the vault factory when the factory asks, within an allowance per
///         period set by the governor (a 2-of-3 GembaMultisig behind a timelock).
///         GMB may come IN only from the factory (a vault's returned share) or the configured funder contract.
///         GMB may go OUT only to the factory (within the allowance) or, by governor decision, anywhere.
///         Every other incoming transfer reverts. (A chain-level bank send or a selfdestruct can still force
///         coins in; no accounting here depends on the balance, so such coins grant nothing.)
contract ValidatorTreasury is ReentrancyGuard {
    address public governor;
    address public pendingGovernor;
    address public factory;
    address public funder;

    uint256 public allowancePerPeriod;   // agmb the factory may draw per period
    uint64 public periodLength;          // seconds
    uint64 public periodStart;
    uint256 public drawnInPeriod;

    event FactorySet(address indexed previousFactory, address indexed newFactory);
    event FunderSet(address indexed previousFunder, address indexed newFunder);
    event AllowanceSet(uint256 allowancePerPeriod, uint64 periodLength);
    event Drawn(address indexed factory, uint256 amount, uint256 drawnInPeriod, uint64 periodStart);
    event Deposited(address indexed from, uint256 amount);
    event GovernorWithdrawal(address indexed to, uint256 amount);
    event GovernorProposed(address indexed current, address indexed proposed);
    event GovernorAccepted(address indexed previous, address indexed current);

    error NotGovernor();
    error NotPendingGovernor();
    error NotFactory();
    error SenderNotAllowed(address sender);
    error ZeroAddress();
    error ZeroAmount();
    error BadPeriod();
    error AllowanceExceeded(uint256 requested, uint256 remaining);
    error InsufficientBalance(uint256 requested, uint256 balance);
    error TransferFailed();

    constructor(address initialGovernor, uint256 allowancePerPeriod_, uint64 periodLength_) {
        if (initialGovernor == address(0)) revert ZeroAddress();
        if (periodLength_ == 0) revert BadPeriod();
        governor = initialGovernor;
        allowancePerPeriod = allowancePerPeriod_;
        periodLength = periodLength_;
        periodStart = uint64(block.timestamp);
        emit GovernorAccepted(address(0), initialGovernor);
        emit AllowanceSet(allowancePerPeriod_, periodLength_);
    }

    modifier onlyGovernor() {
        if (msg.sender != governor) revert NotGovernor();
        _;
    }

    /// @dev Accepts GMB only from the factory (returned shares) or the funder.
    receive() external payable {
        if (msg.sender != factory && msg.sender != funder) revert SenderNotAllowed(msg.sender);
        emit Deposited(msg.sender, msg.value);
    }

    /// @notice Remaining allowance in the current period (rolls over lazily).
    function remainingAllowance() public view returns (uint256) {
        if (block.timestamp >= uint256(periodStart) + periodLength) return allowancePerPeriod;
        return drawnInPeriod >= allowancePerPeriod ? 0 : allowancePerPeriod - drawnInPeriod;
    }

    /// @notice The factory draws `amount` for a vault (approval / bonus). Sent to the factory itself.
    function draw(uint256 amount) external nonReentrant {
        if (msg.sender != factory) revert NotFactory();
        if (amount == 0) revert ZeroAmount();
        if (block.timestamp >= uint256(periodStart) + periodLength) {
            uint256 elapsed = block.timestamp - periodStart;
            // floor to whole periods on purpose (slither divide-before-multiply: intended)
            periodStart += uint64((elapsed / periodLength) * periodLength);
            drawnInPeriod = 0;
        }
        uint256 remaining = allowancePerPeriod > drawnInPeriod ? allowancePerPeriod - drawnInPeriod : 0;
        if (amount > remaining) revert AllowanceExceeded(amount, remaining);
        if (amount > address(this).balance) revert InsufficientBalance(amount, address(this).balance);
        drawnInPeriod += amount;
        emit Drawn(msg.sender, amount, drawnInPeriod, periodStart);
        (bool ok,) = payable(msg.sender).call{value: amount}("");
        if (!ok) revert TransferFailed();
    }

    // ------------------------------------------------------------- governor

    function setFactory(address newFactory) external onlyGovernor {
        if (newFactory == address(0)) revert ZeroAddress();
        emit FactorySet(factory, newFactory);
        factory = newFactory;
    }

    function setFunder(address newFunder) external onlyGovernor {
        if (newFunder == address(0)) revert ZeroAddress();
        emit FunderSet(funder, newFunder);
        funder = newFunder;
    }

    function setAllowance(uint256 allowancePerPeriod_, uint64 periodLength_) external onlyGovernor {
        if (periodLength_ == 0) revert BadPeriod();
        allowancePerPeriod = allowancePerPeriod_;
        periodLength = periodLength_;
        emit AllowanceSet(allowancePerPeriod_, periodLength_);
    }

    /// @notice Governor-only withdrawal outside the allowance (e.g. return to the reserve).
    function withdraw(address payable to, uint256 amount) external onlyGovernor nonReentrant {
        if (to == address(0)) revert ZeroAddress();
        if (amount == 0) revert ZeroAmount();
        if (amount > address(this).balance) revert InsufficientBalance(amount, address(this).balance);
        emit GovernorWithdrawal(to, amount);
        (bool ok,) = to.call{value: amount}("");
        if (!ok) revert TransferFailed();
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
