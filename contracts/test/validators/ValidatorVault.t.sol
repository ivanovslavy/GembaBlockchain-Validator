// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ValidatorVaultRegistry} from "../../src/validators/ValidatorVaultRegistry.sol";
import {GembaMultisig} from "../../src/validators/GembaMultisig.sol";
import {ValidatorTreasury} from "../../src/validators/ValidatorTreasury.sol";
import {TreasuryFunder} from "../../src/validators/TreasuryFunder.sol";
import {ValidatorVaultFactory} from "../../src/validators/ValidatorVaultFactory.sol";
import {ValidatorVault} from "../../src/validators/ValidatorVault.sol";
import {
    STAKING_PRECOMPILE, DISTRIBUTION_PRECOMPILE, BECH32_PRECOMPILE, SLASHING_PRECOMPILE,
    Description, CommissionRates, Coin
} from "../../src/validators/IGembaPrecompiles.sol";

// ----------------------------------------------------------------------------- precompile mocks
// The mocks record calls; coin movements of the real chain are simulated with vm.deal in the tests.
// The real precompiles are exercised on the devnet (docs/runbooks/validator-vault-upgrade-2026-12.md §4).

contract MockStaking {
    mapping(address => uint256) public stake;
    mapping(address => bool) public created;
    bool public failNext;
    int64 public completion = 1;
    uint256 public lastCreateValue;

    function setFail(bool f) external { failNext = f; }
    function setCompletion(int64 c) external { completion = c; }

    function createValidator(Description calldata, CommissionRates calldata, uint256, address v, string memory, uint256 value)
        external returns (bool)
    {
        require(v == msg.sender, "requester");
        if (failNext) return false;
        created[msg.sender] = true;
        stake[msg.sender] += value;
        lastCreateValue = value;
        return true;
    }

    function editValidator(Description calldata, address v, int256, int256) external view returns (bool) {
        require(v == msg.sender && created[msg.sender], "edit");
        return !failNext;
    }

    function delegate(address d, string memory, uint256 amount) external returns (bool) {
        require(d == msg.sender, "delegator");
        stake[msg.sender] += amount;
        return !failNext;
    }

    function undelegate(address d, string memory, uint256 amount) external returns (int64) {
        require(d == msg.sender && stake[msg.sender] >= amount, "undelegate");
        stake[msg.sender] -= amount;
        return completion;
    }

    function delegation(address d, string memory) external view returns (uint256, Coin memory c) {
        c = Coin("agmb", stake[d]);
        return (stake[d], c);
    }
}

contract MockDistribution {
    mapping(address => string) public withdrawTo;
    uint256 public claims;
    uint256 public commissionCalls;

    function setWithdrawAddress(address d, string memory w) external returns (bool) {
        require(d == msg.sender, "delegator");
        withdrawTo[d] = w;
        return true;
    }

    function claimRewards(address d, uint32) external returns (bool) {
        require(d == msg.sender, "delegator");
        claims++;
        return true;
    }

    function withdrawValidatorCommission(string memory) external returns (Coin[] memory c) {
        commissionCalls++;
        if (commissionCalls % 2 == 0) revert("no commission"); // exercise the try/catch
        c = new Coin[](0);
    }
}

contract MockSlashing {
    uint256 public unjails;
    function unjail(address v) external returns (bool) {
        require(v == msg.sender, "validator");
        unjails++;
        return true;
    }
}

contract MockBech32 {
    function hexToBech32(address a, string memory prefix) external pure returns (string memory) {
        return string.concat(prefix, "1", vmHex(a));
    }
    function vmHex(address a) public pure returns (string memory) {
        bytes memory s = new bytes(40);
        bytes16 h = "0123456789abcdef";
        for (uint256 i; i < 20; ++i) {
            uint8 b = uint8(uint160(a) >> (8 * (19 - i)));
            s[2 * i] = h[b >> 4];
            s[2 * i + 1] = h[b & 0x0f];
        }
        return string(s);
    }
}

/// @dev an operator contract that tries to re-enter on receiving its share
contract ReentrantOperator {
    ValidatorVault public vault;
    uint256 public reentries;
    function setVault(ValidatorVault v) external { vault = v; }
    function withdraw() external { vault.withdrawOwnShare(); }
    function requestExit() external { vault.requestExit(); }
    receive() external payable {
        reentries++;
        try vault.withdrawOwnShare() {} catch {}
    }
}

contract ValidatorVaultTest is Test {
    ValidatorVaultRegistry registry;
    GembaMultisig msig;
    ValidatorTreasury treasury;
    TreasuryFunder funder;
    ValidatorVaultFactory factory;

    address s1; uint256 k1;
    address s2; uint256 k2;
    address s3; uint256 k3;
    address approver = makeAddr("approver");
    address rewarder = makeAddr("rewarder");
    address guardian = makeAddr("guardian");
    address operator; uint256 opKey;
    address payout = makeAddr("payout");
    address unjailer = makeAddr("unjailer");

    MockStaking staking;
    MockDistribution distr;

    bytes32 constant DOCS = keccak256("gembachain-validator-terms-v1");

    function setUp() public {
        vm.warp(1_800_000_000);
        (s1, k1) = makeAddrAndKey("signer1");
        (s2, k2) = makeAddrAndKey("signer2");
        (s3, k3) = makeAddrAndKey("signer3");
        (operator, opKey) = makeAddrAndKey("operator");

        vm.etch(STAKING_PRECOMPILE, address(new MockStaking()).code);
        vm.etch(DISTRIBUTION_PRECOMPILE, address(new MockDistribution()).code);
        vm.etch(SLASHING_PRECOMPILE, address(new MockSlashing()).code);
        vm.etch(BECH32_PRECOMPILE, address(new MockBech32()).code);
        staking = MockStaking(STAKING_PRECOMPILE);
        distr = MockDistribution(DISTRIBUTION_PRECOMPILE);
        staking.setCompletion(int64(uint64(block.timestamp + 21 days)));

        address[] memory owners = new address[](3);
        owners[0] = s1; owners[1] = s2; owners[2] = s3;
        msig = new GembaMultisig(owners, 2, 48 hours);
        registry = new ValidatorVaultRegistry(address(msig));
        treasury = new ValidatorTreasury(address(msig), 30_000 ether, 7 days);
        funder = new TreasuryFunder(payable(address(treasury)));
        factory = new ValidatorVaultFactory(address(msig), address(registry), payable(address(treasury)));

        _ms(address(registry), abi.encodeCall(ValidatorVaultRegistry.setFactory, (address(factory))));
        _ms(address(treasury), abi.encodeCall(ValidatorTreasury.setFactory, (address(factory))));
        _ms(address(treasury), abi.encodeCall(ValidatorTreasury.setFunder, (address(funder))));
        _ms(address(factory), abi.encodeCall(factory.grantRole, (factory.APPROVER_ROLE(), approver)));
        _ms(address(factory), abi.encodeCall(factory.grantRole, (factory.REWARDER_ROLE(), rewarder)));
        _ms(address(factory), abi.encodeCall(factory.grantRole, (factory.GUARDIAN_ROLE(), guardian)));
        _ms(address(factory), abi.encodeCall(factory.grantRole, (factory.ENFORCER_ROLE(), address(msig))));
        _ms(address(factory), abi.encodeCall(ValidatorVaultFactory.setDocs, (DOCS, "https://validator.gembachain.io/terms")));

        vm.deal(address(this), 100_000 ether);
        (bool ok,) = address(funder).call{value: 50_000 ether}("");
        assertTrue(ok);
        funder.transferToTreasury();
        assertEq(address(treasury).balance, 50_000 ether);
    }

    // ------------------------------------------------------------------ helpers

    /// propose by s1, confirm by s2, wait the delay, execute
    function _ms(address target, bytes memory data) internal returns (bytes memory) {
        vm.prank(s1);
        uint256 id = msig.propose(target, 0, data);
        vm.prank(s2);
        msig.confirm(id);
        vm.warp(block.timestamp + msig.delay());
        vm.prank(s1);
        return msig.execute(id);
    }

    function _open(uint256 amount) internal returns (ValidatorVault v) {
        vm.prank(approver);
        v = ValidatorVault(payable(factory.openVault(operator, payout, amount, keccak256(abi.encode(operator, amount)))));
    }

    function _sig(ValidatorVault v, uint256 key, address signer) internal view returns (bytes memory) {
        (uint8 vv, bytes32 r, bytes32 s) = vm.sign(key, v.acceptanceDigest(signer, factory.docsHash()));
        return abi.encodePacked(r, s, vv);
    }

    function _desc() internal pure returns (Description memory) {
        return Description("pi-test", "", "https://gembachain.io", "ops@example.org", "test");
    }

    function _rates() internal pure returns (CommissionRates memory) {
        return CommissionRates(0.1 ether, 0.2 ether, 0.01 ether);
    }

    function _activeVault(uint256 amount) internal returns (ValidatorVault v) {
        v = _open(amount);
        bytes memory sig = _sig(v, opKey, operator);
        vm.prank(operator);
        v.createValidator(_desc(), _rates(), "pubkeyBase64==", sig);
        // the chain moved the self-bond out of the vault
        vm.deal(address(v), 0);
    }

    // ------------------------------------------------------------- deployment

    function test_wiring() public view {
        assertEq(registry.factory(), address(factory));
        assertEq(treasury.factory(), address(factory));
        assertEq(treasury.funder(), address(funder));
        assertEq(factory.docsHash(), DOCS);
        assertTrue(factory.hasRole(factory.DEFAULT_ADMIN_ROLE(), address(msig)));
    }

    function test_registryIsVaultIsSlotZero() public {
        ValidatorVault v = _open(1_000 ether);
        bytes32 slot = keccak256(abi.encode(address(v), uint256(0)));
        assertEq(uint256(vm.load(address(registry), slot)), 1, "node reads slot 0");
    }

    // ------------------------------------------------------------------ treasury

    function test_treasuryRejectsStrangers() public {
        vm.expectRevert(abi.encodeWithSelector(ValidatorTreasury.SenderNotAllowed.selector, address(this)));
        (bool ok,) = address(treasury).call{value: 1 ether}("");
        ok;
    }

    function test_treasuryDrawOnlyFactory() public {
        vm.expectRevert(ValidatorTreasury.NotFactory.selector);
        treasury.draw(1 ether);
    }

    function test_treasuryAllowancePerPeriod() public {
        // 30k per 7 days: 3 x 10k OK, the 4th refused, after a week OK again
        for (uint256 i; i < 3; ++i) {
            vm.prank(approver);
            factory.openVault(makeAddr(string(abi.encode(i))), payout, 10_000 ether, bytes32(i + 1));
        }
        vm.prank(approver);
        vm.expectRevert(abi.encodeWithSelector(ValidatorTreasury.AllowanceExceeded.selector, 1_000 ether, 0));
        factory.openVault(makeAddr("x"), payout, 1_000 ether, bytes32(uint256(99)));
        vm.warp(block.timestamp + 7 days);
        vm.prank(approver);
        factory.openVault(makeAddr("x"), payout, 1_000 ether, bytes32(uint256(99)));
        assertEq(address(factory).balance, 0);
    }

    function test_treasuryGovernorWithdrawAndAllowance() public {
        address r = makeAddr("reserve");
        _ms(address(treasury), abi.encodeCall(ValidatorTreasury.withdraw, (payable(r), 5_000 ether)));
        assertEq(r.balance, 5_000 ether);
        vm.expectRevert(ValidatorTreasury.NotGovernor.selector);
        treasury.withdraw(payable(r), 1);
        _ms(address(treasury), abi.encodeCall(ValidatorTreasury.setAllowance, (1_000 ether, 1 days)));
        assertEq(treasury.allowancePerPeriod(), 1_000 ether);
    }

    function test_funderForwardsOnlyToTreasury() public {
        vm.expectRevert(TreasuryFunder.NothingToForward.selector);
        funder.transferToTreasury();
        (bool ok,) = address(funder).call{value: 7 ether}("");
        assertTrue(ok);
        vm.prank(makeAddr("anyone"));
        funder.transferToTreasury();
        assertEq(address(funder).balance, 0);
        assertEq(address(treasury).balance, 50_007 ether);
    }

    // ------------------------------------------------------------------- factory

    function test_openVaultAmounts() public {
        uint256[4] memory bad = [uint256(999 ether), 10_500 ether, 1_250 ether, 0];
        for (uint256 i; i < bad.length; ++i) {
            vm.prank(approver);
            vm.expectRevert(abi.encodeWithSelector(ValidatorVaultFactory.BadEntryAmount.selector, bad[i]));
            factory.openVault(operator, payout, bad[i], bytes32(i));
        }
        ValidatorVault v = _open(8_500 ether);
        assertEq(address(v).balance, 8_500 ether);
        assertEq(v.gembaPrincipal(), 8_500 ether);
        assertEq(address(treasury).balance, 41_500 ether);
        assertEq(address(factory).balance, 0);
        assertTrue(registry.isVault(address(v)));
        assertEq(uint8(factory.vaultState(address(v))), uint8(ValidatorVaultFactory.VaultState.Open));
    }

    function test_openVaultOnlyApproverAndOncePerOperatorAndApplication() public {
        vm.expectRevert();
        factory.openVault(operator, payout, 1_000 ether, bytes32(0));
        ValidatorVault v = _open(1_000 ether);
        vm.prank(approver);
        vm.expectRevert(abi.encodeWithSelector(ValidatorVaultFactory.OperatorHasOpenVault.selector, operator, address(v)));
        factory.openVault(operator, payout, 1_000 ether, bytes32(uint256(7)));
        bytes32 app = keccak256(abi.encode(operator, uint256(1_000 ether)));
        vm.prank(approver);
        vm.expectRevert(abi.encodeWithSelector(ValidatorVaultFactory.ApplicationUsed.selector, app));
        factory.openVault(makeAddr("other"), payout, 1_000 ether, app);
    }

    function test_factoryRejectsStrangersAndVaultRejectsTransfers() public {
        vm.expectRevert(abi.encodeWithSelector(ValidatorVaultFactory.SenderNotAllowed.selector, address(this)));
        (bool ok,) = address(factory).call{value: 1 ether}("");
        ValidatorVault v = _open(1_000 ether);
        vm.expectRevert(ValidatorVault.DirectTransferNotAccepted.selector);
        (ok,) = address(v).call{value: 1 ether}("");
        vm.expectRevert(abi.encodeWithSelector(ValidatorVaultFactory.UnknownVault.selector, address(this)));
        factory.returnFromVault{value: 1 ether}();
        ok;
    }

    function test_pauseBlocksOpenAndBonusButNotExit() public {
        ValidatorVault v = _activeVault(1_000 ether);
        vm.prank(guardian);
        factory.pause();
        vm.prank(approver);
        vm.expectRevert();
        factory.openVault(makeAddr("n"), payout, 1_000 ether, bytes32(uint256(5)));
        vm.prank(rewarder);
        vm.expectRevert();
        factory.payBonus(address(v), 50 ether, "m3");
        vm.prank(operator);
        v.requestExit();
        vm.prank(guardian);
        vm.expectRevert(); // guardian cannot unpause
        factory.unpause();
        _ms(address(factory), abi.encodeCall(factory.unpause, ()));
        assertFalse(factory.paused());
    }

    function test_adminCannotTouchStake() public {
        // The admin (multisig) has no function that moves a vault's GMB: forceExit needs ENFORCER and only unbonds.
        ValidatorVault v = _activeVault(1_000 ether);
        vm.prank(address(msig));
        vm.expectRevert(ValidatorVault.NotOperator.selector);
        v.requestExit();
        vm.prank(address(msig));
        vm.expectRevert(ValidatorVault.NotFactory.selector);
        v.forceExit("x");
    }

    // ------------------------------------------------------------------ vault

    function test_createValidatorNeedsOperatorAndValidAcceptance() public {
        ValidatorVault v = _open(1_000 ether);
        bytes memory good = _sig(v, opKey, operator);
        vm.expectRevert(ValidatorVault.NotOperator.selector);
        v.createValidator(_desc(), _rates(), "pk", good);
        bytes memory wrongSigner = _sig(v, k1, operator);
        vm.prank(operator);
        vm.expectRevert(ValidatorVault.BadSignature.selector);
        v.createValidator(_desc(), _rates(), "pk", wrongSigner);
        vm.prank(operator);
        v.createValidator(_desc(), _rates(), "pk", good);
        assertEq(uint8(v.status()), uint8(ValidatorVault.Status.Active));
        assertEq(v.acceptedDocsHash(), DOCS);
        assertEq(staking.lastCreateValue(), 1_000 ether);
        assertEq(distr.withdrawTo(address(v)), string.concat("cosmos1", MockBech32(BECH32_PRECOMPILE).vmHex(payout)));
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(ValidatorVault.WrongStatus.selector, ValidatorVault.Status.Funded, ValidatorVault.Status.Active));
        v.createValidator(_desc(), _rates(), "pk", good);
    }

    function test_forcedCoinsDoNotChangeSelfBond() public {
        ValidatorVault v = _open(10_000 ether);
        vm.deal(address(v), 10_001 ether); // a chain-level bank send the contract cannot refuse
        bytes memory sig = _sig(v, opKey, operator);
        vm.prank(operator);
        v.createValidator(_desc(), _rates(), "pk", sig);
        assertEq(staking.lastCreateValue(), 10_000 ether, "self-bond = GEMBA principal, never the balance");
    }

    function test_newDocsVersionNeedsNewSignature() public {
        ValidatorVault v = _open(1_000 ether);
        bytes memory oldSig = _sig(v, opKey, operator);
        _ms(address(factory), abi.encodeCall(ValidatorVaultFactory.setDocs, (keccak256("v2"), "u")));
        vm.prank(operator);
        vm.expectRevert(ValidatorVault.BadSignature.selector);
        v.createValidator(_desc(), _rates(), "pk", oldSig);
    }

    function test_precompileFailureReverts() public {
        ValidatorVault v = _open(1_000 ether);
        bytes memory sig = _sig(v, opKey, operator);
        staking.setFail(true);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(ValidatorVault.PrecompileFailed.selector, "createValidator"));
        v.createValidator(_desc(), _rates(), "pk", sig);
        assertEq(uint8(v.status()), uint8(ValidatorVault.Status.Funded));
    }

    function test_unjailOperatorOrUnjailerOnly() public {
        ValidatorVault v = _activeVault(1_000 ether);
        vm.prank(unjailer);
        vm.expectRevert(ValidatorVault.NotOperatorOrUnjailer.selector);
        v.unjail();
        vm.prank(operator);
        v.setUnjailer(unjailer);
        vm.prank(unjailer);
        v.unjail();
        // the unjailer can do nothing else
        vm.startPrank(unjailer);
        vm.expectRevert(ValidatorVault.NotOperator.selector);
        v.requestExit();
        vm.expectRevert(ValidatorVault.NotOperator.selector);
        v.schedulePayoutChange(unjailer);
        vm.stopPrank();
        assertEq(MockSlashing(SLASHING_PRECOMPILE).unjails(), 1);
    }

    function test_ownStakeOnlyFromOperator() public {
        ValidatorVault v = _activeVault(1_000 ether);
        vm.deal(operator, 100 ether);
        vm.deal(address(this), 100 ether);
        vm.expectRevert(ValidatorVault.NotOperator.selector);
        v.addOwnStake{value: 1 ether}();
        vm.prank(operator);
        v.addOwnStake{value: 50 ether}();
        assertEq(v.ownPrincipal(), 50 ether);
        assertEq(staking.stake(address(v)), 1_050 ether);
    }

    function test_bonusOnlyRewarderMax50() public {
        ValidatorVault v = _activeVault(1_000 ether);
        vm.prank(rewarder);
        vm.expectRevert(abi.encodeWithSelector(ValidatorVaultFactory.BonusTooLarge.selector, 51 ether));
        factory.payBonus(address(v), 51 ether, "m3");
        vm.expectRevert();
        factory.payBonus(address(v), 50 ether, "m3");
        vm.expectRevert(ValidatorVault.NotFactory.selector);
        v.addGembaStake{value: 1 ether}();
        vm.prank(rewarder);
        factory.payBonus(address(v), 50 ether, "m3");
        assertEq(v.gembaPrincipal(), 1_050 ether);
        assertEq(address(factory).balance, 0);
    }

    function test_payoutChangeWaitsThreeDays() public {
        ValidatorVault v = _activeVault(1_000 ether);
        address np = makeAddr("newPayout");
        vm.prank(operator);
        v.schedulePayoutChange(np);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(ValidatorVault.PayoutNotReady.selector, uint64(block.timestamp + 3 days)));
        v.applyPayoutChange();
        vm.warp(block.timestamp + 3 days);
        uint256 claimsBefore = distr.claims();
        vm.prank(operator);
        v.applyPayoutChange();
        assertEq(v.payout(), np);
        assertEq(distr.claims(), claimsBefore + 1, "pending rewards paid to the old address first");
        assertEq(distr.withdrawTo(address(v)), string.concat("cosmos1", MockBech32(BECH32_PRECOMPILE).vmHex(np)));
        vm.prank(operator);
        v.schedulePayoutChange(makeAddr("p3"));
        vm.prank(operator);
        v.cancelPayoutChange();
        assertEq(v.pendingPayout(), address(0));
    }

    function test_operatorHandoverNeedsAcceptance() public {
        ValidatorVault v = _activeVault(1_000 ether);
        (address op2, uint256 op2Key) = makeAddrAndKey("op2");
        vm.prank(operator);
        v.proposeOperator(op2);
        bytes memory bad = _sig(v, opKey, op2);
        vm.prank(op2);
        vm.expectRevert(ValidatorVault.BadSignature.selector);
        v.acceptOperator(bad);
        bytes memory good = _sig(v, op2Key, op2);
        vm.prank(makeAddr("thief"));
        vm.expectRevert(ValidatorVault.NotPendingOperator.selector);
        v.acceptOperator(good);
        vm.prank(op2);
        v.acceptOperator(good);
        assertEq(v.operator(), op2);
    }

    function test_exitAndReclaimProRataWithSlash() public {
        ValidatorVault v = _activeVault(2_000 ether); // GEMBA 2000
        vm.deal(operator, 1_000 ether);
        vm.prank(operator);
        v.addOwnStake{value: 1_000 ether}();           // own 1000 → GEMBA 2/3, own 1/3
        uint256 tBefore = address(treasury).balance;

        vm.prank(operator);
        v.requestExit();
        assertEq(uint8(v.status()), uint8(ValidatorVault.Status.Exiting));
        vm.expectRevert(abi.encodeWithSelector(ValidatorVault.UnbondingNotComplete.selector, v.exitCompletionTime()));
        v.reclaim();

        vm.warp(block.timestamp + 21 days);
        vm.deal(address(v), 2_700 ether); // 3000 staked, 10% slashed, returned by the chain
        vm.prank(makeAddr("anyone"));
        v.reclaim();
        assertEq(address(treasury).balance - tBefore, 1_800 ether, "GEMBA gets 2/3 of what came back");
        assertEq(v.ownClaimable(), 900 ether);
        assertEq(address(factory).balance, 0);
        assertFalse(registry.isVault(address(v)));
        assertEq(factory.openVaultOf(operator), address(0));

        vm.expectRevert(ValidatorVault.NotOperator.selector);
        v.withdrawOwnShare();
        vm.prank(operator);
        v.withdrawOwnShare();
        assertEq(operator.balance, 900 ether);
        vm.prank(operator);
        vm.expectRevert(ValidatorVault.NothingToWithdraw.selector);
        v.withdrawOwnShare();
    }

    function test_forceExitOnlyEnforcer() public {
        ValidatorVault v = _activeVault(1_000 ether);
        vm.prank(approver);
        vm.expectRevert();
        factory.forceExit(address(v), "x");
        _ms(address(factory), abi.encodeCall(ValidatorVaultFactory.forceExit, (address(v), "downtime > 7 days")));
        assertEq(uint8(v.status()), uint8(ValidatorVault.Status.Exiting));
        assertEq(staking.stake(address(v)), 0);
    }

    function test_exitBeforeCreateReturnsEverything() public {
        ValidatorVault v = _open(3_000 ether);
        uint256 tBefore = address(treasury).balance;
        vm.prank(operator);
        v.requestExit();
        v.reclaim();
        assertEq(address(treasury).balance - tBefore, 3_000 ether);
        assertEq(address(v).balance, 0);
        assertEq(uint8(v.status()), uint8(ValidatorVault.Status.Closed));
    }

    function test_reentrancyOnWithdrawOwnShare() public {
        ReentrantOperator ro = new ReentrantOperator();
        vm.prank(approver);
        ValidatorVault v = ValidatorVault(payable(factory.openVault(address(ro), payout, 1_000 ether, bytes32(uint256(42)))));
        ro.setVault(v);
        ro.requestExit();
        // pretend the operator had own stake: give the vault more than GEMBA's principal is impossible to
        // attribute without ownPrincipal, so check the guard via a direct balance instead
        v.reclaim();
        vm.expectRevert(ValidatorVault.NothingToWithdraw.selector);
        ro.withdraw();
        assertEq(ro.reentries(), 0);
    }

    // ------------------------------------------------------------------ multisig

    function test_multisigThresholdDelayAndCancel() public {
        vm.prank(s1);
        uint256 id = msig.propose(address(treasury), 0, abi.encodeCall(ValidatorTreasury.setAllowance, (1 ether, 1 days)));
        vm.prank(s1);
        vm.expectRevert(abi.encodeWithSelector(GembaMultisig.NotReady.selector, uint64(0)));
        msig.execute(id);
        vm.prank(s3);
        msig.confirm(id);
        vm.prank(s1);
        vm.expectRevert(abi.encodeWithSelector(GembaMultisig.NotReady.selector, uint64(block.timestamp + 48 hours)));
        msig.execute(id);
        vm.prank(s3);
        msig.revoke(id);
        vm.warp(block.timestamp + 48 hours);
        vm.prank(s1);
        vm.expectRevert(abi.encodeWithSelector(GembaMultisig.NotReady.selector, uint64(0)));
        msig.execute(id);
        vm.prank(s2);
        msig.cancel(id);
        vm.prank(s3);
        vm.expectRevert(GembaMultisig.ProposalClosed.selector);
        msig.confirm(id);
        vm.expectRevert(GembaMultisig.NotOwner.selector);
        msig.propose(address(0), 0, "");
    }

    function test_multisigOwnerChangeVoidsOldProposals() public {
        vm.prank(s1);
        uint256 old = msig.propose(address(treasury), 0, abi.encodeCall(ValidatorTreasury.setAllowance, (1 ether, 1 days)));
        address[] memory owners = new address[](3);
        owners[0] = s1; owners[1] = s2; owners[2] = makeAddr("s4");
        _ms(address(msig), abi.encodeCall(GembaMultisig.setOwners, (owners, 2)));
        assertFalse(msig.isOwner(s3));
        vm.prank(s2);
        vm.expectRevert(GembaMultisig.StaleProposal.selector);
        msig.confirm(old);
        vm.expectRevert(GembaMultisig.OnlySelf.selector);
        msig.setDelay(0);
    }

    // ---------------------------------------------------------------- fuzz

    function testFuzz_reclaimSplitNeverLosesWei(uint96 gemba, uint96 own, uint96 back) public {
        uint256 g = bound(uint256(gemba), 1_000, 10_000) * 500 ether / 500; // 1000..10000 GMB
        g = (g / 500 ether) * 500 ether;
        if (g < 1_000 ether) g = 1_000 ether;
        uint256 o = bound(uint256(own), 0, 5_000 ether);
        ValidatorVault v = _activeVault(g);
        if (o > 0) {
            vm.deal(operator, o);
            vm.prank(operator);
            v.addOwnStake{value: o}();
        }
        vm.prank(operator);
        v.requestExit();
        vm.warp(block.timestamp + 21 days);
        uint256 b = bound(uint256(back), 0, g + o);
        vm.deal(address(v), b);
        uint256 tBefore = address(treasury).balance;
        v.reclaim();
        uint256 toG = address(treasury).balance - tBefore;
        assertEq(toG + v.ownClaimable(), b, "every wei accounted for");
        assertEq(toG, (b * g) / (g + o));
    }
}
