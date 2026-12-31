// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/// @title TreasuryFunder — the only inlet of the ValidatorTreasury besides the factory
/// @notice One job: forward GMB to the treasury. Anyone may send GMB here (e.g. the GEMBA reserve) and
///         anyone may push the balance on; it can go nowhere else. The treasury address is fixed at deploy.
contract TreasuryFunder is ReentrancyGuard {
    address payable public immutable treasury;

    event Received(address indexed from, uint256 amount);
    event Forwarded(address indexed caller, uint256 amount);

    error ZeroAddress();
    error NothingToForward();
    error TransferFailed();

    constructor(address payable treasury_) {
        if (treasury_ == address(0)) revert ZeroAddress();
        treasury = treasury_;
    }

    receive() external payable {
        emit Received(msg.sender, msg.value);
    }

    /// @notice Send the whole balance to the treasury.
    function transferToTreasury() external nonReentrant {
        uint256 amount = address(this).balance;
        if (amount == 0) revert NothingToForward();
        emit Forwarded(msg.sender, amount);
        (bool ok,) = treasury.call{value: amount}("");
        if (!ok) revert TransferFailed();
    }
}
