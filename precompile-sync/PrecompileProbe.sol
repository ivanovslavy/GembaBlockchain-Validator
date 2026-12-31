// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

/*
 * PrecompileProbe — adversarial TEST HARNESS (not a product contract) for the EVM ⇄ Cosmos state
 * sync of the staking (0x…0800) and distribution (0x…0801) precompiles, plus our own wrapper in
 * front of the staking precompile: x/valgate's CapEnforcingStakingMsgServer, which RECORDS the
 * §6 daily bond-increase counter before every precompile delegate/redelegate.
 *
 * The questions (from public review of the testnet, r/solidity 12/2026, plus our own):
 *   1. delegate, then revert the whole tx        → no delegation, no §6 charge left behind
 *   2. delegate inside a sub-call that reverts,
 *      caught by try/catch (outer tx succeeds)   → same: the snapshot revert must also roll back
 *                                                  the Cosmos writes AND the valgate counter
 *   3. two delegates in one tx                   → counted cumulatively against the cap; if the
 *                                                  second is refused, the first is rolled back too
 *   4. first delegate kept, second caught        → exactly the first one is charged and bonded
 *   5. undelegate + redelegate + claim in one tx → rewards paid ONCE (no double withdrawal = no mint)
 *   6. delegate, then read/spend own balance     → the EVM balance already reflects the bank debit
 *
 * The contract is the delegator: the precompile only accepts delegatorAddress == msg.sender.
 * Every mutating function is owner-only so nobody else can drive it on a public network, and
 * every observation is both emitted and stored so the runner (run.sh) can compare it with the
 * Cosmos-side state after the tx.
 */

struct Coin {
    string denom;
    uint256 amount;
}

struct DecCoin {
    string denom;
    uint256 amount;
    uint8 precision;
}

interface IStaking {
    function delegate(address delegatorAddress, string memory validatorAddress, uint256 amount) external returns (bool);
    function undelegate(address delegatorAddress, string memory validatorAddress, uint256 amount) external returns (int64);
    function redelegate(address delegatorAddress, string memory src, string memory dst, uint256 amount) external returns (int64);
    function delegation(address delegatorAddress, string memory validatorAddress) external view returns (uint256 shares, Coin memory balance);
}

interface IDistribution {
    function claimRewards(address delegatorAddress, uint32 maxRetrieve) external returns (bool);
    function delegationRewards(address delegatorAddress, string memory validatorAddress) external view returns (DecCoin[] memory);
}

contract PrecompileProbe {
    IStaking private constant STAKING = IStaking(0x0000000000000000000000000000000000000800);
    IDistribution private constant DIST = IDistribution(0x0000000000000000000000000000000000000801);

    address public immutable owner;

    // Last observations (read by run.sh after each tx).
    uint256 public lastBalBefore;
    uint256 public lastBalAfter;
    uint256 public lastDelegation;
    uint256 public lastRewardsExpected;
    uint256 public lastRewardsPaid;
    bool public lastInnerFailed;

    error NotOwner();
    error OnlySelf();
    error ZeroAmount();
    error DeliberateRevert();
    error PrecompileReturnedFalse();
    error InnerShouldHaveReverted();
    error TransferFailed();

    event Observed(string test, uint256 balBefore, uint256 balAfter, uint256 delegation, bool innerFailed);
    event RewardsObserved(uint256 expected, uint256 paid);
    event Funded(address indexed from, uint256 amount);
    event Swept(address indexed to, uint256 amount);

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    modifier onlySelf() {
        if (msg.sender != address(this)) revert OnlySelf();
        _;
    }

    constructor() {
        owner = msg.sender;
    }

    receive() external payable {
        emit Funded(msg.sender, msg.value);
    }

    function delegationOf(string calldata val) public view returns (uint256) {
        (, Coin memory c) = STAKING.delegation(address(this), val);
        return c.amount;
    }

    // ---- plain delegate (baseline + "does the cap still have room?" probe) ----
    function delegateTo(string calldata val, uint256 amount) external onlyOwner {
        if (amount == 0) revert ZeroAmount();
        if (!STAKING.delegate(address(this), val, amount)) revert PrecompileReturnedFalse();
        _observe("delegateTo", address(this).balance, val, false);
    }

    // ---- 1. delegate then revert the whole tx ----
    function delegateThenRevert(string calldata val, uint256 amount) external onlyOwner {
        if (!STAKING.delegate(address(this), val, amount)) revert PrecompileReturnedFalse();
        revert DeliberateRevert();
    }

    // ---- 2. delegate in a sub-call that reverts; caught, outer tx succeeds ----
    function tryInnerDelegateRevert(string calldata val, uint256 amount) external onlyOwner {
        uint256 b0 = address(this).balance;
        bool failed;
        try this.innerDelegateThenRevert(val, amount) {
            revert InnerShouldHaveReverted();
        } catch {
            failed = true;
        }
        _observe("tryInnerDelegateRevert", b0, val, failed);
    }

    function innerDelegateThenRevert(string calldata val, uint256 amount) external onlySelf {
        if (!STAKING.delegate(address(this), val, amount)) revert PrecompileReturnedFalse();
        revert DeliberateRevert();
    }

    // ---- 3. two delegates in one tx (both must fit the cap, else the whole tx reverts) ----
    function delegateTwice(string calldata val, uint256 a, uint256 b) external onlyOwner {
        uint256 b0 = address(this).balance;
        if (!STAKING.delegate(address(this), val, a)) revert PrecompileReturnedFalse();
        if (!STAKING.delegate(address(this), val, b)) revert PrecompileReturnedFalse();
        _observe("delegateTwice", b0, val, false);
    }

    // ---- 4. first delegate kept, second (over cap) caught ----
    function firstOkSecondCaught(string calldata val, uint256 a, uint256 b) external onlyOwner {
        uint256 b0 = address(this).balance;
        if (!STAKING.delegate(address(this), val, a)) revert PrecompileReturnedFalse();
        bool failed;
        try this.innerDelegate(val, b) {} catch {
            failed = true;
        }
        _observe("firstOkSecondCaught", b0, val, failed);
    }

    function innerDelegate(string calldata val, uint256 amount) external onlySelf {
        if (!STAKING.delegate(address(this), val, amount)) revert PrecompileReturnedFalse();
    }

    // ---- 5. undelegate + redelegate + claim in ONE tx: rewards must be paid exactly once ----
    // expected = floor(pending rewards on src) + floor(pending rewards on dst), read in the same
    // tx before anything moves; paid = the balance increase across the three calls (the undelegated
    // amount goes to an unbonding entry, the redelegated amount never touches the balance).
    function undelegateRedelegateClaim(string calldata src, string calldata dst, uint256 undelegateAmt, uint256 redelegateAmt)
        external
        onlyOwner
    {
        uint256 expected = _pending(src) + _pending(dst);
        uint256 b0 = address(this).balance;
        STAKING.undelegate(address(this), src, undelegateAmt);
        STAKING.redelegate(address(this), src, dst, redelegateAmt);
        if (!DIST.claimRewards(address(this), 10)) revert PrecompileReturnedFalse();
        uint256 b1 = address(this).balance;
        lastRewardsExpected = expected;
        lastRewardsPaid = b1 - b0;
        emit RewardsObserved(expected, b1 - b0);
        _observe("undelegateRedelegateClaim", b0, src, false);
    }

    // delegationRewards REVERTS ("no delegation for (address, validator) tuple") when there is no
    // delegation yet — e.g. the redelegation destination — which simply means 0 pending.
    function _pending(string calldata val) private view returns (uint256 total) {
        try DIST.delegationRewards(address(this), val) returns (DecCoin[] memory r) {
            for (uint256 i = 0; i < r.length; i++) {
                // NB: `amount` is ALREADY the truncated integer in base units (cosmos/evm
                // NewDecCoinsResponse: Amount = TruncateInt()); `precision` (18) is only a label.
                // Dividing by 10**precision again reads every reward as 0 — a footgun we hit.
                total += r[i].amount;
            }
        } catch {
            return 0;
        }
    }

    // ---- 6. delegate, then spend the whole balance in the same tx ----
    // If the EVM still saw the pre-delegation balance, this would try to send coins that were
    // already bonded (revert at best, coins out of thin air at worst).
    function delegateThenSweep(string calldata val, uint256 amount) external onlyOwner {
        uint256 b0 = address(this).balance;
        if (!STAKING.delegate(address(this), val, amount)) revert PrecompileReturnedFalse();
        uint256 b1 = address(this).balance;
        lastBalBefore = b0;
        lastBalAfter = b1;
        lastDelegation = delegationOf(val);
        emit Observed("delegateThenSweep", b0, b1, lastDelegation, false);
        (bool ok, ) = owner.call{value: b1}("");
        if (!ok) revert TransferFailed();
        emit Swept(owner, b1);
    }

    // Cleanup after a live run: unbond what the probe delegated (coins return after unbonding_time).
    function undelegateFrom(string calldata val, uint256 amount) external onlyOwner {
        STAKING.undelegate(address(this), val, amount);
        _observe("undelegateFrom", address(this).balance, val, false);
    }

    function sweep() external onlyOwner {
        uint256 b = address(this).balance;
        (bool ok, ) = owner.call{value: b}("");
        if (!ok) revert TransferFailed();
        emit Swept(owner, b);
    }

    function _observe(string memory test, uint256 b0, string calldata val, bool innerFailed) private {
        lastBalBefore = b0;
        lastBalAfter = address(this).balance;
        lastDelegation = delegationOf(val);
        lastInnerFailed = innerFailed;
        emit Observed(test, b0, lastBalAfter, lastDelegation, innerFailed);
    }
}
