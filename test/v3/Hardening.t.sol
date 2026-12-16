// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "./Base.t.sol";

/// @notice What the code review of 02.10 found, each held by a test.
contract HardeningV3Test is V3Base {
    // ───────────── blueprints: only the very first skips the wait ─────────────

    function test_onlyTheFirstBlueprint_skipsTheWait() public {
        LotteryFactoryV3 f = new LotteryFactoryV3(admin);
        RoundDeployerV1 a = new RoundDeployerV1(address(f));
        RoundDeployerV1 b = new RoundDeployerV1(address(f));
        vm.startPrank(admin);
        f.proposeDeployer(1, address(a));
        f.proposeDeployer(2, address(b)); // proposed while the factory still had none
        f.activateDeployer(1);
        vm.expectRevert(LotteryFactoryV3.TooEarly.selector);
        f.activateDeployer(2);
        vm.warp(block.timestamp + 48 hours - 1);
        vm.expectRevert(LotteryFactoryV3.TooEarly.selector);
        f.activateDeployer(2);
        vm.warp(block.timestamp + 1);
        f.activateDeployer(2);
        vm.stopPrank();
        assertEq(f.deployerCount(), 2);
    }

    function test_reproposing_restartsTheWait() public {
        RoundDeployerV1 b = new RoundDeployerV1(address(factory));
        RoundDeployerV1 c = new RoundDeployerV1(address(factory));
        vm.startPrank(admin);
        factory.proposeDeployer(2, address(b));
        vm.warp(block.timestamp + 47 hours);
        factory.proposeDeployer(2, address(c)); // swapped at the last hour
        vm.warp(block.timestamp + 1 hours);
        vm.expectRevert(LotteryFactoryV3.TooEarly.selector);
        factory.activateDeployer(2);
        vm.warp(block.timestamp + 47 hours);
        factory.activateDeployer(2);
        vm.stopPrank();
        assertEq(factory.deployerOf(2), address(c));
    }

    function test_partnerDelay_isZeroOrAtLeast48h() public {
        bytes memory cfg = abi.encode(_cfg());
        vm.startPrank(admin);
        vm.expectRevert(LotteryFactoryV3.BadDelay.selector);
        factory.createLine("x", admin, operator, 1, cfg, 1);
        vm.expectRevert(LotteryFactoryV3.BadDelay.selector);
        factory.createLine("x", admin, operator, 1, cfg, 48 hours - 1);
        factory.createLine("x", admin, operator, 1, cfg, 48 hours);
        factory.createLine("y", admin, operator, 1, cfg, 7 days);
        vm.stopPrank();
    }

    function test_reproposingLineUpdate_restartsItsWait() public {
        vm.startPrank(admin);
        uint256 id = factory.createLine("p", admin, operator, 1, abi.encode(_cfg()), 48 hours);
        RoundConfigV1 memory c = _cfg();
        c.ticketPrice = 1_000_000;
        factory.proposeLineUpdate(id, admin, operator, 1, abi.encode(c));
        vm.warp(block.timestamp + 47 hours);
        c.ticketPrice = 9_000_000;
        factory.proposeLineUpdate(id, admin, operator, 1, abi.encode(c));
        vm.warp(block.timestamp + 1 hours);
        vm.expectRevert(LotteryFactoryV3.TooEarly.selector);
        factory.applyLineUpdate(id);
        vm.warp(block.timestamp + 47 hours);
        factory.applyLineUpdate(id);
        vm.stopPrank();
        assertEq(abi.decode(factory.getLine(id).cfgData, (RoundConfigV1)).ticketPrice, 9_000_000);
    }

    // ───────────── a draw VRF never answered ─────────────

    function test_vrfTimeout_throughTheFactory_unsticksTheLine() public {
        LotteryRoundV3 r = _newRound(0);
        _buyMany(r, 5);
        vm.warp(r.roundEndTime());
        vm.prank(operator);
        factory.initiateDraw(0);

        // the operator's role on the round is gone (lost or revoked key)
        vm.prank(admin);
        r.revokeRole(OPERATOR_ROLE, operator);

        vm.prank(admin);
        vm.expectRevert(LotteryRoundV3.VRFNotTimedOut.selector);
        factory.cancelDueToVRFTimeout(0);
        vm.warp(block.timestamp + 24 hours);
        vm.prank(stranger);
        vm.expectRevert(LotteryFactoryV3.NotAuthorized.selector);
        factory.cancelDueToVRFTimeout(0);
        vm.prank(admin);
        factory.cancelDueToVRFTimeout(0);
        assertEq(uint8(r.state()), 3);

        vm.prank(_wallet(0));
        r.claimRefund();
        assertEq(usdc.balanceOf(_wallet(0)), PRICE);
        vm.prank(operator);
        factory.createRound(0); // the line goes on
    }

    function test_automation_cancelsATimedOutDraw() public {
        vm.prank(admin);
        factory.setLineAutomation(0, true, false);
        LotteryRoundV3 r = _newRound(0);
        _buyMany(r, 5);
        vm.warp(r.roundEndTime());
        (, bytes memory data) = factory.checkUpkeep(abi.encode(uint256(0)));
        factory.performUpkeep(data);
        assertEq(uint8(r.state()), 1);
        (bool needed,) = factory.checkUpkeep(abi.encode(uint256(0)));
        assertFalse(needed, "still waiting for VRF");
        vm.warp(block.timestamp + 24 hours);
        (needed, data) = factory.checkUpkeep(abi.encode(uint256(0)));
        assertTrue(needed);
        factory.performUpkeep(data);
        assertEq(uint8(r.state()), 3);
    }

    // ───────────── money that belongs to nobody ─────────────

    function test_cancelledRound_surplusLeaves_ticketMoneyStays() public {
        LotteryRoundV3 r = _newRound(0);
        _buy(r, _wallet(1), 2);
        _buy(r, _pseudo(77), 1);
        usdc.mint(address(r), 500); // sent here by mistake
        vm.expectRevert(LotteryRoundV3.InvalidState.selector);
        r.withdrawRemainder(); // not while the round is open
        vm.warp(r.roundEndTime());
        vm.prank(operator);
        r.cancelRound("x");
        assertEq(r.refundsOutstanding(), 3 * PRICE);

        r.withdrawRemainder();
        assertEq(usdc.balanceOf(treasury), 500);
        assertEq(usdc.balanceOf(address(r)), 3 * PRICE, "ticket money untouched");
        vm.expectRevert(LotteryRoundV3.NothingToWithdraw.selector);
        r.withdrawRemainder();

        vm.prank(_wallet(1));
        r.claimRefund();
        assertEq(r.refundsOutstanding(), PRICE);
        vm.expectRevert(LotteryRoundV3.NothingToWithdraw.selector);
        r.withdrawRemainder();
        vm.prank(backend);
        r.claimRefundFor(_pseudo(77), _wallet(2));
        assertEq(usdc.balanceOf(address(r)), 0);
        assertEq(r.refundsOutstanding(), 0);
    }

    // ───────────── recipients ─────────────

    /// The round's own address can be known before it exists; money sent to
    /// itself would never leave.
    function test_roundItself_cannotBeARecipient() public {
        address next = vm.computeCreateAddress(address(deployer), vm.getNonce(address(deployer)));
        RoundConfigV1 memory c = _cfg();
        c.feeRecipients[0] = next;
        vm.prank(admin);
        factory.proposeLineUpdate(0, admin, operator, 1, abi.encode(c));
        vm.prank(operator);
        vm.expectRevert(LotteryRoundV3.InvalidAddress.selector);
        factory.createRound(0);

        c = _cfg();
        c.forfeitRecipient = next;
        vm.prank(admin);
        factory.proposeLineUpdate(0, admin, operator, 1, abi.encode(c));
        vm.prank(operator);
        vm.expectRevert(LotteryRoundV3.InvalidAddress.selector);
        factory.createRound(0);
    }

    function test_usdcAndCoordinator_mustBeContracts() public {
        RoundConfigV1 memory c = _cfg();
        c.usdc = stranger;
        vm.prank(admin);
        factory.proposeLineUpdate(0, admin, operator, 1, abi.encode(c));
        vm.prank(operator);
        vm.expectRevert(LotteryRoundV3.InvalidAddress.selector);
        factory.createRound(0);

        c = _cfg();
        c.vrfCoordinator = stranger;
        vm.prank(admin);
        factory.proposeLineUpdate(0, admin, operator, 1, abi.encode(c));
        vm.prank(operator);
        vm.expectRevert(LotteryRoundV3.InvalidAddress.selector);
        factory.createRound(0);
    }

    /// Fee slots and the forfeit slot move independently, each by its own holder.
    function test_sameKey_asTreasuryAndForfeitRecipient_movesEachSeparately() public {
        RoundConfigV1 memory c = _cfg();
        c.forfeitRecipient = treasury;
        vm.prank(admin);
        factory.proposeLineUpdate(0, admin, operator, 1, abi.encode(c));
        LotteryRoundV3 r = _completed(5, 50);

        vm.prank(treasury);
        r.setFeePayout(0, _wallet(1));
        assertEq(r.treasury(), _wallet(1));
        assertEq(r.forfeitRecipient(), treasury, "the forfeit slot did not move");
        vm.prank(treasury);
        r.setForfeitPayout(_wallet(2));
        assertEq(r.forfeitRecipient(), _wallet(2));
        vm.prank(treasury);
        vm.expectRevert(LotteryRoundV3.NotAuthorized.selector);
        r.setForfeitPayout(_wallet(3)); // no longer his
    }

    // ───────────── roles ─────────────

    function test_admin_cannotRenounce_othersCan() public {
        LotteryRoundV3 r = _newRound(0);
        vm.prank(admin);
        vm.expectRevert(LotteryRoundV3.NotAuthorized.selector);
        r.renounceRole(0x00, admin);
        assertTrue(r.hasRole(0x00, admin));
        vm.prank(operator);
        r.renounceRole(OPERATOR_ROLE, operator);
        assertFalse(r.hasRole(OPERATOR_ROLE, operator));
    }

    function test_chainlinkOwnership_cannotBeTaken() public {
        LotteryRoundV3 r = _newRound(0);
        address[4] memory callers = [admin, operator, backend, stranger];
        for (uint256 i = 0; i < callers.length; i++) {
            vm.startPrank(callers[i]);
            vm.expectRevert();
            r.transferOwnership(callers[i]);
            vm.expectRevert();
            r.acceptOwnership();
            vm.stopPrank();
        }
        assertEq(r.owner(), address(deployer));
    }

    // ───────────── edges of money and time ─────────────

    function test_zeroFee_roundWorks() public {
        RoundConfigV1 memory c = _cfg();
        c.platformFeeBps = 0;
        vm.prank(admin);
        factory.proposeLineUpdate(0, admin, operator, 1, abi.encode(c));
        LotteryRoundV3 r = _completed(5, 51);
        assertEq(r.feeOwed(), 0);
        assertEq(r.prizesOutstanding(), 5 * PRICE);
        r.withdrawFee(0); // a zero share is still marked paid
        assertTrue(r.feePaid(0));
        vm.expectRevert(LotteryRoundV3.AlreadyClaimed.selector);
        r.withdrawFee(0);
        _assertSolvent(r);
    }

    function test_feeShareThatRoundsToZero_isHarmless() public {
        RoundConfigV1 memory c = _cfg();
        c.ticketPrice = 1; // one millionth of a dollar: the fee itself is tiny
        c.feeRecipients = new address[](2);
        c.feeRecipients[0] = treasury;
        c.feeRecipients[1] = _wallet(70);
        c.feeSharesBps = new uint16[](2);
        c.feeSharesBps[0] = 9999;
        c.feeSharesBps[1] = 1;
        vm.prank(admin);
        factory.proposeLineUpdate(0, admin, operator, 1, abi.encode(c));
        LotteryRoundV3 r = _completed(20, 52);
        assertEq(r.feeOwed(), 3);
        assertEq(r.feeShare(1), 0);
        assertEq(r.feeShare(0), 3);
        r.withdrawFee(1);
        r.withdrawFee(0);
        assertEq(r.feeUnpaid(), 0);
        _assertSolvent(r);
    }

    /// A pause that begins after the window has closed does not reopen it.
    function test_pauseAfterDeadline_doesNotReopenTheWindow() public {
        LotteryRoundV3 r = _completed(5, 53);
        (address[3] memory w,) = r.getWinners();
        vm.warp(r.claimDeadline() + 1 hours);
        vm.prank(operator);
        r.pause();
        vm.warp(block.timestamp + 10 days);
        vm.prank(w[0]);
        vm.expectRevert(LotteryRoundV3.ClaimWindowClosed.selector);
        r.claimPrize(); // deadline moved with the clock, but stays behind "now"
        vm.prank(admin);
        r.unpause();
        vm.prank(backend);
        vm.expectRevert(LotteryRoundV3.ClaimWindowClosed.selector);
        r.claimPrizeFor(w[0], w[0]);
        r.sweepExpired(w[0]);
    }

    function test_repeatedPauses_addUp() public {
        LotteryRoundV3 r = _completed(5, 54);
        uint256 deadline = r.claimDeadline();
        for (uint256 i = 0; i < 3; i++) {
            vm.warp(block.timestamp + 1 days);
            vm.prank(operator);
            r.pause();
            vm.warp(block.timestamp + 2 days);
            vm.prank(admin);
            r.unpause();
        }
        assertEq(r.claimDeadline(), deadline + 6 days);
        vm.prank(admin);
        vm.expectRevert(LotteryRoundV3.InvalidState.selector);
        r.unpause();
    }

    function test_pauseInCancelledRound_leavesOwnRefundsOpen() public {
        LotteryRoundV3 r = _newRound(0);
        _buy(r, _wallet(1), 1);
        vm.warp(r.roundEndTime());
        vm.prank(operator);
        r.cancelRound("x");
        vm.prank(operator);
        r.pause();
        vm.warp(block.timestamp + 30 days);
        assertEq(r.claimDeadline(), 0);
        vm.prank(_wallet(1));
        r.claimRefund();
        vm.prank(admin);
        r.unpause();
        assertEq(r.pausedTotal(), 0);
    }

    // ───────────── so that the factory never has to be replaced ─────────────

    function test_disabledBlueprint_isOutOfUse_atOnce_forGood() public {
        RoundDeployerV1 v2 = new RoundDeployerV1(address(factory));
        vm.startPrank(admin);
        factory.proposeDeployer(2, address(v2));
        vm.warp(block.timestamp + 48 hours);
        factory.activateDeployer(2);
        vm.expectRevert(LotteryFactoryV3.UnknownBlueprint.selector);
        factory.disableDeployer(9);
        vm.stopPrank();

        LotteryRoundV3 live = _newRound(0); // built from blueprint 1, before the fault was found
        vm.prank(operator);
        vm.expectRevert();
        factory.disableDeployer(1);
        vm.prank(admin);
        factory.disableDeployer(1);

        // the live round plays out
        _buyMany(live, 5);
        _draw(live, 60);
        (address[3] memory w,) = live.getWinners();
        vm.prank(backend);
        live.claimPrizeFor(w[0], w[0]);

        // no new round from it, no line moved to it, no version reused
        vm.prank(operator);
        vm.expectRevert(LotteryFactoryV3.UnknownBlueprint.selector);
        factory.createRound(0);
        vm.startPrank(admin);
        vm.expectRevert(LotteryFactoryV3.UnknownBlueprint.selector);
        factory.createLine("x", admin, operator, 1, abi.encode(_cfg()), 0);
        vm.expectRevert(LotteryFactoryV3.VersionTaken.selector);
        factory.proposeDeployer(1, address(v2));

        // the line moves to the sound blueprint and goes on
        factory.proposeLineUpdate(0, admin, operator, 2, abi.encode(_cfg()));
        vm.stopPrank();
        LotteryRoundV3 next = _newRound(0);
        assertEq(factory.versionOf(address(next)), 2);
    }

    function test_disabledBlueprint_stopsAutoCreate() public {
        vm.prank(admin);
        factory.setLineAutomation(0, true, true);
        _completed(5, 61);
        (bool needed,) = factory.checkUpkeep(abi.encode(uint256(0)));
        assertTrue(needed);
        vm.prank(admin);
        factory.disableDeployer(1);
        (needed,) = factory.checkUpkeep(abi.encode(uint256(0)));
        assertFalse(needed);
        vm.expectRevert(LotteryFactoryV3.NothingToDo.selector);
        factory.performUpkeep(abi.encode(uint256(0), uint8(2)));
    }

    function test_factory_cannotLoseItsLastAdmin() public {
        assertEq(factory.adminCount(), 1);
        vm.startPrank(admin);
        vm.expectRevert(LotteryFactoryV3.LastAdmin.selector);
        factory.renounceRole(0x00, admin);
        vm.expectRevert(LotteryFactoryV3.LastAdmin.selector);
        factory.revokeRole(0x00, admin);

        // rotation to a new Safe: add the new one, then drop the old
        address newSafe = makeAddr("newSafe");
        factory.grantRole(0x00, newSafe);
        factory.grantRole(0x00, newSafe); // granting twice counts once
        assertEq(factory.adminCount(), 2);
        factory.renounceRole(0x00, admin);
        vm.stopPrank();
        assertEq(factory.adminCount(), 1);
        assertFalse(factory.hasRole(0x00, admin));

        vm.startPrank(newSafe);
        factory.revokeRole(0x00, admin); // not an admin any more: nothing happens
        assertEq(factory.adminCount(), 1);
        vm.expectRevert(LotteryFactoryV3.LastAdmin.selector);
        factory.revokeRole(0x00, newSafe);
        vm.stopPrank();
    }

    function test_lineDelay_canOnlyGrow() public {
        vm.startPrank(admin);
        vm.expectRevert(LotteryFactoryV3.BadDelay.selector);
        factory.raiseLineConfigDelay(0, 1 hours); // below what a partner's line may have
        factory.raiseLineConfigDelay(0, 48 hours);
        vm.expectRevert(LotteryFactoryV3.BadDelay.selector);
        factory.raiseLineConfigDelay(0, 48 hours);
        factory.raiseLineConfigDelay(0, 72 hours);
        vm.expectRevert(LotteryFactoryV3.BadDelay.selector);
        factory.raiseLineConfigDelay(0, 60 hours);
        vm.expectRevert(LotteryFactoryV3.BadDelay.selector);
        factory.raiseLineConfigDelay(0, 8 days);

        // from now on a change to this line waits
        factory.proposeLineUpdate(0, admin, operator, 1, abi.encode(_cfg()));
        vm.expectRevert(LotteryFactoryV3.TooEarly.selector);
        factory.applyLineUpdate(0);
        vm.stopPrank();
    }

    /// The round decides what automation does; the factory only asks and tells.
    function test_roundAutomation_onlyThroughOperatorRole_onlyWhenDue() public {
        LotteryRoundV3 r = _newRound(0);
        _buyMany(r, 5);
        assertFalse(r.automationDue());
        vm.prank(stranger);
        vm.expectRevert();
        r.automationPerform();
        vm.prank(operator);
        vm.expectRevert(LotteryRoundV3.NothingDue.selector);
        r.automationPerform(); // nothing due yet

        vm.warp(r.roundEndTime());
        assertTrue(r.automationDue());
        vm.prank(operator);
        r.automationPerform();
        assertEq(uint8(r.state()), 1);
        assertFalse(r.automationDue());

        vm.warp(block.timestamp + 24 hours);
        assertTrue(r.automationDue());
        vm.prank(operator);
        r.automationPerform();
        assertEq(uint8(r.state()), 3);
        assertFalse(r.automationDue());
        assertEq(r.refundsOutstanding(), 5 * PRICE);
    }

    /// A change that was waiting when its blueprint was taken out of use is not applied.
    function test_pendingUpdate_toDisabledBlueprint_isRefused() public {
        RoundDeployerV1 v2 = new RoundDeployerV1(address(factory));
        vm.startPrank(admin);
        factory.proposeDeployer(2, address(v2));
        vm.warp(block.timestamp + 48 hours);
        factory.activateDeployer(2);
        uint256 id = factory.createLine("p", admin, operator, 1, abi.encode(_cfg()), 48 hours);
        factory.proposeLineUpdate(id, admin, operator, 2, abi.encode(_cfg()));
        factory.disableDeployer(2);
        vm.warp(block.timestamp + 48 hours);
        vm.expectRevert(LotteryFactoryV3.UnknownBlueprint.selector);
        factory.applyLineUpdate(id);
        factory.cancelLineUpdate(id);
        vm.stopPrank();
        assertEq(factory.getLine(id).blueprintVersion, 1);
        _newRound(id); // the line still works on its sound blueprint
    }
}
