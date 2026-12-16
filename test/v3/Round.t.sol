// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "./Base.t.sol";

contract RoundV3Test is V3Base {
    // ───────────── creation, roles ─────────────

    function test_roles_comeFromConfig_deployerGetsNone() public {
        LotteryRoundV3 r = _newRound(0);
        assertTrue(r.hasRole(0x00, admin));
        assertTrue(r.hasRole(OPERATOR_ROLE, operator));
        assertTrue(r.hasRole(OPERATOR_ROLE, address(factory)));
        assertTrue(r.hasRole(BACKEND_ROLE, backend));
        assertFalse(r.hasRole(0x00, address(deployer)));
        assertFalse(r.hasRole(OPERATOR_ROLE, address(deployer)));
        assertFalse(r.hasRole(BACKEND_ROLE, address(deployer)));
        assertFalse(r.hasRole(0x00, address(factory)));
        assertEq(r.factory(), address(factory));
        assertEq(r.lineId(), 0);
        assertEq(r.blueprintVersion(), 1);
        assertEq(r.TICKET_PRICE(), PRICE);
    }

    /// The Chainlink owner is the deployer, which cannot call anything. Whoever
    /// could call setCoordinator could choose the winners.
    function test_setCoordinator_closedToEveryRole() public {
        LotteryRoundV3 r = _newRound(0);
        assertEq(r.owner(), address(deployer));
        address[4] memory callers = [admin, operator, backend, stranger];
        for (uint256 i = 0; i < callers.length; i++) {
            vm.prank(callers[i]);
            vm.expectRevert();
            r.setCoordinator(stranger);
        }
        vm.prank(address(factory));
        vm.expectRevert();
        r.setCoordinator(stranger);
    }

    function test_fakeCoordinator_cannotFulfill() public {
        LotteryRoundV3 r = _newRound(0);
        _buyMany(r, 5);
        vm.warp(r.roundEndTime());
        vm.prank(operator);
        r.initiateDraw();
        uint256[] memory words = new uint256[](3);
        vm.prank(stranger);
        vm.expectRevert();
        r.rawFulfillRandomWords(1, words);
    }

    // ───────────── tickets ─────────────

    function test_buy_onlyBackend_onlyWhileOpen() public {
        LotteryRoundV3 r = _newRound(0);
        vm.prank(stranger);
        vm.expectRevert();
        r.buyTicketFor(_wallet(1), 1);

        _buy(r, _wallet(1), 2);
        assertEq(r.ticketCount(_wallet(1)), 2);
        assertEq(usdc.balanceOf(address(r)), 2 * PRICE);

        vm.warp(r.roundEndTime());
        vm.prank(backend);
        vm.expectRevert(LotteryRoundV3.RoundEnded.selector);
        r.buyTicketFor(_wallet(1), 1);
    }

    function test_draw_needsEndAndMinimum() public {
        LotteryRoundV3 r = _newRound(0);
        _buyMany(r, 4);
        vm.prank(operator);
        vm.expectRevert(LotteryRoundV3.RoundNotEnded.selector);
        r.initiateDraw();
        vm.warp(r.roundEndTime());
        vm.prank(operator);
        vm.expectRevert(LotteryRoundV3.MinParticipantsNotMet.selector);
        r.initiateDraw();
    }

    // ───────────── draw ─────────────

    function test_draw_feeAndPrizesAddUpToPool_noTransfers() public {
        LotteryRoundV3 r = _completed(7, 1);
        uint256 pool = 7 * PRICE;
        (, uint256[3] memory p) = r.getWinners();
        assertEq(r.feeOwed() + p[0] + p[1] + p[2], pool, "fee + prizes != pool");
        assertEq(r.feeOwed(), pool * 1500 / 10000);
        assertEq(r.prizesOutstanding(), pool - r.feeOwed());
        // Nothing left the contract in the callback.
        assertEq(usdc.balanceOf(address(r)), pool);
        assertEq(usdc.balanceOf(treasury), 0);
        assertEq(uint8(r.state()), 2);
        _assertSolvent(r);
    }

    function testFuzz_draw_exactSplit_distinctTickets(uint256 seed, uint16 tickets, uint256 donation) public {
        tickets = uint16(bound(tickets, 5, 60));
        donation = bound(donation, 0, 1_000_000);
        LotteryRoundV3 r = _newRound(0);
        _buyMany(r, tickets);
        usdc.mint(address(r), donation); // sent before the draw: enlarges the pool
        _draw(r, seed);

        (address[3] memory w, uint256[3] memory p) = r.getWinners();
        // every wallet bought one ticket, so distinct tickets mean distinct winners
        assertTrue(w[0] != w[1] && w[0] != w[2] && w[1] != w[2], "same ticket twice");
        assertEq(r.feeOwed() + p[0] + p[1] + p[2], uint256(tickets) * PRICE + donation);
        _assertSolvent(r);
    }

    function test_draw_threeTickets_isEnough() public {
        RoundConfigV1 memory c = _cfg();
        c.minParticipants = 3;
        vm.prank(admin);
        factory.proposeLineUpdate(0, admin, operator, 1, abi.encode(c));
        for (uint256 seed = 0; seed < 40; seed++) {
            LotteryRoundV3 r = _newRound(0);
            _buyMany(r, 3);
            _draw(r, seed);
            (address[3] memory w,) = r.getWinners();
            assertTrue(w[0] != w[1] && w[0] != w[2] && w[1] != w[2]);
        }
    }

    function test_draw_callbackFitsGas_atFullRound() public {
        RoundConfigV1 memory c = _cfg();
        c.callbackGasLimit = 350_000; // the lowest the settings allow
        vm.prank(admin);
        factory.proposeLineUpdate(0, admin, operator, 1, abi.encode(c));
        LotteryRoundV3 r = _newRound(0);
        vm.startPrank(backend);
        for (uint256 i = 0; i < 100; i++) {
            r.buyTicketFor(_wallet(i), 100);
        }
        vm.stopPrank();
        assertEq(r.getParticipantCount(), 10000);
        _draw(r, 42); // asserts the callback succeeded within 350k
    }

    function test_vrfTimeout_cancels_andLateCallbackFails() public {
        LotteryRoundV3 r = _newRound(0);
        _buyMany(r, 5);
        vm.warp(r.roundEndTime());
        vm.prank(operator);
        r.initiateDraw();
        vm.prank(operator);
        vm.expectRevert(LotteryRoundV3.VRFNotTimedOut.selector);
        r.cancelDueToVRFTimeout();
        vm.warp(block.timestamp + 24 hours);
        vm.prank(operator);
        r.cancelDueToVRFTimeout();
        assertEq(uint8(r.state()), 3);
        uint256[] memory words = new uint256[](3);
        assertFalse(coordinator.fulfill(address(r), r.vrfRequestId(), words));
    }

    // ───────────── payPrize ─────────────

    function _winner(LotteryRoundV3 r, uint256 place) internal view returns (address w, uint256 total) {
        (address[3] memory ws,) = r.getWinners();
        w = ws[place];
        total = r.prizeTotal(w);
    }

    function test_payPrize_splits90_10() public {
        LotteryRoundV3 r = _completed(10, 3);
        (address w, uint256 total) = _winner(r, 0);
        address referrer = _wallet(999);
        address[] memory to = new address[](2);
        uint256[] memory amt = new uint256[](2);
        to[0] = w;
        to[1] = referrer;
        amt[1] = total / 10;
        amt[0] = total - amt[1];

        vm.prank(backend);
        r.payPrize(w, to, amt);

        assertEq(usdc.balanceOf(w), amt[0]);
        assertEq(usdc.balanceOf(referrer), amt[1]);
        assertTrue(r.hasClaimed(w));
        assertEq(r.getPrizeAmount(w), 0);
        assertEq(r.prizeTotal(w), total, "prizeTotal must not drop to zero");
        _assertSolvent(r);

        vm.prank(backend);
        vm.expectRevert(LotteryRoundV3.AlreadyClaimed.selector);
        r.payPrize(w, to, amt);
    }

    function test_payPrize_threeRecipients_andLimits() public {
        LotteryRoundV3 r = _completed(10, 4);
        (address w, uint256 total) = _winner(r, 1);
        address[] memory to = new address[](3);
        uint256[] memory amt = new uint256[](3);
        to[0] = w;
        to[1] = _wallet(1001);
        to[2] = _wallet(1002);
        amt[0] = total - 2;
        amt[1] = 1;
        amt[2] = 1;
        vm.prank(backend);
        r.payPrize(w, to, amt);
        assertEq(usdc.balanceOf(to[1]), 1);

        (address w2, uint256 total2) = _winner(r, 0);
        address[] memory four = new address[](4);
        uint256[] memory fourAmt = new uint256[](4);
        vm.prank(backend);
        vm.expectRevert(LotteryRoundV3.InvalidAmount.selector);
        r.payPrize(w2, four, fourAmt);

        address[] memory none = new address[](0);
        uint256[] memory noneAmt = new uint256[](0);
        vm.prank(backend);
        vm.expectRevert(LotteryRoundV3.InvalidAmount.selector);
        r.payPrize(w2, none, noneAmt);
        total2;
    }

    function test_payPrize_wrongSum_reverts() public {
        LotteryRoundV3 r = _completed(10, 5);
        (address w, uint256 total) = _winner(r, 0);
        vm.startPrank(backend);
        vm.expectRevert(LotteryRoundV3.InvalidAmount.selector);
        r.payPrize(w, _one(w), _one(total - 1));
        vm.expectRevert(LotteryRoundV3.InvalidAmount.selector);
        r.payPrize(w, _one(w), _one(total + 1));
        address[] memory to = new address[](2);
        uint256[] memory amt = new uint256[](2);
        to[0] = w;
        to[1] = _wallet(1);
        amt[0] = total;
        amt[1] = 0;
        vm.expectRevert(LotteryRoundV3.InvalidAmount.selector);
        r.payPrize(w, to, amt);
        vm.stopPrank();
        assertFalse(r.hasClaimed(w));
    }

    function test_payPrize_refusesUnspendableRecipients() public {
        LotteryRoundV3 r = _completed(10, 6);
        (address w, uint256 total) = _winner(r, 0);
        vm.startPrank(backend);
        vm.expectRevert(LotteryRoundV3.InvalidAddress.selector);
        r.payPrize(w, _one(_pseudo(251056211)), _one(total));
        vm.expectRevert(LotteryRoundV3.InvalidAddress.selector);
        r.payPrize(w, _one(address(r)), _one(total));
        vm.expectRevert(LotteryRoundV3.InvalidAddress.selector);
        r.payPrize(w, _one(address(0)), _one(total));
        vm.expectRevert(LotteryRoundV3.InvalidAddress.selector);
        r.claimPrizeFor(w, _pseudo(251056211));
        vm.stopPrank();
    }

    function test_payPrize_onlyBackend_onlyWinner() public {
        LotteryRoundV3 r = _completed(10, 7);
        (address w, uint256 total) = _winner(r, 0);
        vm.prank(stranger);
        vm.expectRevert();
        r.payPrize(w, _one(stranger), _one(total));
        vm.prank(w);
        vm.expectRevert();
        r.payPrize(w, _one(w), _one(total));
        vm.prank(backend);
        vm.expectRevert(LotteryRoundV3.NotWinner.selector);
        r.payPrize(stranger, _one(stranger), _one(1));
    }

    /// A Telegram winner is a pseudo-address: the backend pays to the wallet he named.
    function test_payPrize_telegramWinner_paidToNamedWallet() public {
        LotteryRoundV3 r = _newRound(0);
        for (uint256 i = 0; i < 5; i++) {
            _buy(r, _pseudo(1000 + i), 1);
        }
        _draw(r, 8);
        (address w, uint256 total) = _winner(r, 0);
        assertTrue(RoundConfigLib.isPseudo(w));
        address named = _wallet(5);
        vm.prank(backend);
        r.claimPrizeFor(w, named);
        assertEq(usdc.balanceOf(named), total);
    }

    function test_sameAddress_onTwoPlaces_paidOnce_inFull() public {
        LotteryRoundV3 r = _newRound(0);
        address whale = _wallet(77);
        _buy(r, whale, 5); // all five tickets are his: he takes all three places
        _draw(r, 9);
        (address[3] memory w, uint256[3] memory p) = r.getWinners();
        assertEq(w[0], whale);
        assertEq(w[1], whale);
        assertEq(w[2], whale);
        assertEq(r.prizeTotal(whale), p[0] + p[1] + p[2]);
        vm.prank(backend);
        r.claimPrizeFor(whale, whale);
        assertEq(usdc.balanceOf(whale), p[0] + p[1] + p[2]);
        assertEq(r.prizesOutstanding(), 0);
        _assertSolvent(r);
    }

    function test_payPrize_blacklistedRecipient_revertsWhole_prizeIntact() public {
        LotteryRoundV3 r = _completed(10, 10);
        (address w, uint256 total) = _winner(r, 0);
        address referrer = _wallet(999);
        usdc.setBlacklisted(referrer, true);
        address[] memory to = new address[](2);
        uint256[] memory amt = new uint256[](2);
        to[0] = w;
        to[1] = referrer;
        amt[0] = total - 5;
        amt[1] = 5;
        vm.prank(backend);
        vm.expectRevert();
        r.payPrize(w, to, amt);
        assertFalse(r.hasClaimed(w));
        assertEq(usdc.balanceOf(w), 0);
        // the backend re-routes
        to[1] = _wallet(1000);
        vm.prank(backend);
        r.payPrize(w, to, amt);
        assertEq(usdc.balanceOf(w), total - 5);
    }

    // ───────────── direct claim ─────────────

    function test_directClaim_opensExactlyAfterDelay() public {
        LotteryRoundV3 r = _completed(10, 11);
        (address w, uint256 total) = _winner(r, 0);
        uint256 opens = r.directClaimOpensAt();
        assertEq(opens, r.completedTime() + 24 hours);

        vm.prank(w);
        vm.expectRevert(LotteryRoundV3.DirectClaimNotOpen.selector);
        r.claimPrize();

        vm.warp(opens - 1);
        vm.prank(w);
        vm.expectRevert(LotteryRoundV3.DirectClaimNotOpen.selector);
        r.claimPrize();

        vm.warp(opens);
        vm.prank(w);
        r.claimPrize();
        assertEq(usdc.balanceOf(w), total);

        vm.prank(w);
        vm.expectRevert(LotteryRoundV3.AlreadyClaimed.selector);
        r.claimPrize();
        vm.prank(backend);
        vm.expectRevert(LotteryRoundV3.AlreadyClaimed.selector);
        r.claimPrizeFor(w, w);
    }

    function test_directClaim_afterBackendPaid_reverts() public {
        LotteryRoundV3 r = _completed(10, 12);
        (address w,) = _winner(r, 0);
        vm.prank(backend);
        r.claimPrizeFor(w, w);
        vm.warp(r.directClaimOpensAt());
        vm.prank(w);
        vm.expectRevert(LotteryRoundV3.AlreadyClaimed.selector);
        r.claimPrize();
    }

    function test_directClaim_nonWinner_reverts() public {
        LotteryRoundV3 r = _completed(10, 13);
        vm.warp(r.directClaimOpensAt());
        vm.prank(stranger);
        vm.expectRevert(LotteryRoundV3.NotWinner.selector);
        r.claimPrize();
    }

    // ───────────── claim window ─────────────

    function test_window_closesExactlyAtDeadline_forEveryPath() public {
        LotteryRoundV3 r = _completed(10, 14);
        (address w0, uint256 t0) = _winner(r, 0);
        (address w1,) = _winner(r, 1);
        (address w2,) = _winner(r, 2);
        uint256 deadline = r.claimDeadline();
        assertEq(deadline, r.completedTime() + 15 days);

        vm.expectRevert(LotteryRoundV3.ClaimWindowOpen.selector);
        r.sweepExpired(w0);

        vm.warp(deadline - 1);
        vm.prank(backend);
        r.claimPrizeFor(w0, w0); // the last second still pays
        assertEq(usdc.balanceOf(w0), t0);
        vm.expectRevert(LotteryRoundV3.ClaimWindowOpen.selector);
        r.sweepExpired(w1);

        vm.warp(deadline);
        vm.prank(backend);
        vm.expectRevert(LotteryRoundV3.ClaimWindowClosed.selector);
        r.claimPrizeFor(w1, w1);
        uint256 t1 = r.prizeTotal(w1);
        vm.prank(backend);
        vm.expectRevert(LotteryRoundV3.ClaimWindowClosed.selector);
        r.payPrize(w1, _one(w1), _one(t1));
        vm.prank(w2);
        vm.expectRevert(LotteryRoundV3.ClaimWindowClosed.selector);
        r.claimPrize();
    }

    function test_sweepExpired_byAnyone_marksOnly_thenWithdraw() public {
        LotteryRoundV3 r = _completed(10, 15);
        (address w0, uint256 t0) = _winner(r, 0);
        vm.warp(r.claimDeadline());

        uint256 before = usdc.balanceOf(address(r));
        vm.prank(stranger);
        r.sweepExpired(w0);
        assertTrue(r.forfeited(w0));
        assertFalse(r.hasClaimed(w0));
        assertEq(r.forfeitOwed(), t0);
        assertEq(r.getPrizeAmount(w0), 0);
        assertEq(usdc.balanceOf(address(r)), before, "sweep must move no money");
        _assertSolvent(r);

        vm.expectRevert(LotteryRoundV3.AlreadyClaimed.selector);
        r.sweepExpired(w0);
        vm.expectRevert(LotteryRoundV3.NotWinner.selector);
        r.sweepExpired(stranger);

        vm.prank(stranger);
        r.withdrawForfeits();
        assertEq(usdc.balanceOf(forfeitTo), t0);
        assertEq(usdc.balanceOf(treasury), 0, "forfeits do not go to the treasury");
        assertEq(r.forfeitOwed(), 0);
        vm.expectRevert(LotteryRoundV3.NothingToWithdraw.selector);
        r.withdrawForfeits();
        _assertSolvent(r);
    }

    function test_blacklistedForfeitRecipient_locksNothingElse() public {
        LotteryRoundV3 r = _completed(10, 16);
        (address w0,) = _winner(r, 0);
        (address w1,) = _winner(r, 1);
        (address w2,) = _winner(r, 2);
        usdc.setBlacklisted(forfeitTo, true);
        vm.warp(r.claimDeadline());
        r.sweepExpired(w0);
        r.sweepExpired(w1);
        r.sweepExpired(w2);
        vm.expectRevert();
        r.withdrawForfeits();
        // the fee still leaves
        r.withdrawFee(0);
        assertEq(usdc.balanceOf(treasury), r.feeOwed());
        // the recipient moves his own address and collects
        address fresh = _wallet(4242);
        vm.prank(forfeitTo);
        r.setForfeitPayout(fresh);
        r.withdrawForfeits();
        assertEq(usdc.balanceOf(fresh), r.prizeTotal(w0) + r.prizeTotal(w1) + r.prizeTotal(w2));
        assertEq(usdc.balanceOf(address(r)), 0);
    }

    // ───────────── pause ─────────────

    function test_pause_stopsBackendPaths_notPeoplesExits() public {
        LotteryRoundV3 r = _completed(10, 17);
        (address w0, uint256 t0) = _winner(r, 0);
        (address w1,) = _winner(r, 1);

        vm.prank(operator);
        r.pause();

        vm.startPrank(backend);
        vm.expectRevert(LotteryRoundV3.IsPaused.selector);
        r.claimPrizeFor(w1, w1);
        vm.expectRevert(LotteryRoundV3.IsPaused.selector);
        r.payPrize(w1, _one(w1), _one(1));
        vm.stopPrank();

        // the fee leaves, and the winner's own exit opens on time
        r.withdrawFee(0);
        vm.warp(r.directClaimOpensAt());
        vm.prank(w0);
        r.claimPrize();
        assertEq(usdc.balanceOf(w0), t0);
        _assertSolvent(r);
    }

    function test_pause_stopsBuying() public {
        LotteryRoundV3 r = _newRound(0);
        vm.prank(admin);
        r.pause();
        vm.prank(backend);
        vm.expectRevert(LotteryRoundV3.IsPaused.selector);
        r.buyTicketFor(_wallet(1), 1);
    }

    function test_unpause_onlyAdmin() public {
        LotteryRoundV3 r = _completed(10, 18);
        vm.prank(stranger);
        vm.expectRevert(LotteryRoundV3.NotAuthorized.selector);
        r.pause();
        vm.prank(operator);
        r.pause();
        vm.prank(operator);
        vm.expectRevert();
        r.unpause();
        vm.prank(backend);
        vm.expectRevert();
        r.unpause();
        vm.prank(admin);
        r.unpause();
        assertFalse(r.paused());
    }

    function test_pause_stopsTheDeadlineClock() public {
        LotteryRoundV3 r = _completed(10, 19);
        (address w0, uint256 t0) = _winner(r, 0);
        uint256 deadline = r.claimDeadline();

        vm.warp(r.completedTime() + 10 days);
        vm.prank(operator);
        r.pause();
        vm.warp(block.timestamp + 20 days); // well past the original deadline
        assertGt(block.timestamp, deadline);
        assertGt(r.claimDeadline(), block.timestamp, "deadline must keep moving while paused");

        // forfeiture is impossible during the pause
        vm.expectRevert(LotteryRoundV3.IsPaused.selector);
        r.sweepExpired(w0);

        vm.prank(admin);
        r.unpause();
        assertEq(r.claimDeadline(), deadline + 20 days);
        vm.expectRevert(LotteryRoundV3.ClaimWindowOpen.selector);
        r.sweepExpired(w0);

        // five days remain, as before the pause
        vm.warp(deadline + 20 days - 1);
        vm.prank(backend);
        r.claimPrizeFor(w0, _wallet(500));
        assertEq(usdc.balanceOf(_wallet(500)), t0);
    }

    function test_pauseBeforeDraw_countsOnlyFromCompletion() public {
        LotteryRoundV3 r = _newRound(0);
        _buyMany(r, 5);
        vm.prank(operator);
        r.pause(); // paused while still open
        _draw(r, 20); // the draw itself is never blocked
        uint256 done = r.completedTime();
        vm.warp(done + 3 days);
        vm.prank(admin);
        r.unpause();
        assertEq(r.claimDeadline(), done + 15 days + 3 days);
    }

    function test_admin_revokesBackend_onLiveRound() public {
        LotteryRoundV3 r = _completed(10, 21);
        (address w0, uint256 t0) = _winner(r, 0);
        address newBackend = makeAddr("newBackend");
        vm.startPrank(admin);
        r.revokeRole(BACKEND_ROLE, backend);
        r.grantRole(BACKEND_ROLE, newBackend);
        vm.stopPrank();
        vm.prank(backend);
        vm.expectRevert();
        r.claimPrizeFor(w0, backend);
        vm.prank(newBackend);
        r.claimPrizeFor(w0, w0);
        assertEq(usdc.balanceOf(w0), t0);
    }

    function test_operatorAndBackend_cannotGrantRoles() public {
        LotteryRoundV3 r = _newRound(0);
        vm.prank(operator);
        vm.expectRevert();
        r.grantRole(BACKEND_ROLE, stranger);
        vm.prank(backend);
        vm.expectRevert();
        r.grantRole(BACKEND_ROLE, stranger);
        vm.prank(address(factory));
        vm.expectRevert();
        r.grantRole(BACKEND_ROLE, stranger);
    }

    // ───────────── fee split ─────────────

    function _splitLine(uint16[] memory shares) internal returns (address[] memory rec) {
        RoundConfigV1 memory c = _cfg();
        uint256 n = shares.length;
        rec = new address[](n);
        for (uint256 i = 0; i < n; i++) {
            rec[i] = makeAddr(string(abi.encodePacked("fee", vm.toString(i))));
        }
        c.feeRecipients = rec;
        c.feeSharesBps = shares;
        vm.prank(admin);
        factory.proposeLineUpdate(0, admin, operator, 1, abi.encode(c));
    }

    function test_feeSplit_fourRecipients_addsUpExactly() public {
        uint16[] memory shares = new uint16[](4);
        shares[0] = 3333;
        shares[1] = 3333;
        shares[2] = 3333;
        shares[3] = 1;
        address[] memory rec = _splitLine(shares);
        LotteryRoundV3 r = _completed(7, 22);

        uint256 sum = 0;
        for (uint256 i = 0; i < 4; i++) {
            sum += r.feeShare(i);
        }
        assertEq(sum, r.feeOwed(), "shares must add up to the fee");

        for (uint256 i = 4; i > 0; i--) {
            vm.prank(stranger); // anyone may trigger a payout
            r.withdrawFee(i - 1);
            assertEq(usdc.balanceOf(rec[i - 1]), r.feeShare(i - 1));
            _assertSolvent(r);
        }
        assertEq(r.feeUnpaid(), 0);
        vm.expectRevert(LotteryRoundV3.AlreadyClaimed.selector);
        r.withdrawFee(2);
        vm.expectRevert(LotteryRoundV3.InvalidAmount.selector);
        r.withdrawFee(4);
        assertEq(r.treasury(), rec[0]);
    }

    function testFuzz_feeSplit_addsUp(uint16 a, uint16 b, uint16 tickets, uint256 seed) public {
        a = uint16(bound(a, 1, 9998));
        b = uint16(bound(b, 1, 9999 - a));
        tickets = uint16(bound(tickets, 5, 40));
        uint16[] memory shares = new uint16[](3);
        shares[0] = 10000 - a - b;
        shares[1] = a;
        shares[2] = b;
        _splitLine(shares);
        LotteryRoundV3 r = _completed(tickets, seed);
        assertEq(r.feeShare(0) + r.feeShare(1) + r.feeShare(2), r.feeOwed());
        r.withdrawFee(1);
        r.withdrawFee(0);
        r.withdrawFee(2);
        assertEq(r.feeUnpaid(), 0);
        assertEq(usdc.balanceOf(address(r)), r.prizesOutstanding());
    }

    function test_feeSplit_blacklistedRecipient_holdsNobodyElse() public {
        uint16[] memory shares = new uint16[](2);
        shares[0] = 8000;
        shares[1] = 2000;
        address[] memory rec = _splitLine(shares);
        LotteryRoundV3 r = _completed(10, 23);
        usdc.setBlacklisted(rec[1], true);

        vm.expectRevert();
        r.withdrawFee(1);
        r.withdrawFee(0);
        assertEq(usdc.balanceOf(rec[0]), r.feeShare(0));

        // nobody but the recipient himself can move his address
        vm.prank(admin);
        vm.expectRevert(LotteryRoundV3.NotAuthorized.selector);
        r.setFeePayout(1, _wallet(1));
        vm.prank(rec[0]);
        vm.expectRevert(LotteryRoundV3.NotAuthorized.selector);
        r.setFeePayout(1, _wallet(1)); // another recipient's slot
        vm.prank(rec[1]);
        vm.expectRevert(LotteryRoundV3.NotAuthorized.selector);
        r.setFeePayout(2, _wallet(1)); // no such slot
        vm.prank(rec[1]);
        vm.expectRevert(LotteryRoundV3.InvalidAddress.selector);
        r.setFeePayout(1, _pseudo(5)); // nowhere money could be spent from
        vm.prank(rec[1]);
        vm.expectRevert(LotteryRoundV3.NotAuthorized.selector);
        r.setForfeitPayout(_wallet(1)); // he is not the forfeit recipient

        address fresh = _wallet(4343);
        vm.prank(rec[1]);
        r.setFeePayout(1, fresh);
        r.withdrawFee(1);
        assertEq(usdc.balanceOf(fresh), r.feeShare(1));
        assertEq(r.feeRecipientAt(1), fresh);
        assertEq(r.feeRecipientCount(), 2);
    }

    function test_withdrawFee_notBeforeDraw() public {
        LotteryRoundV3 r = _newRound(0);
        _buyMany(r, 5);
        vm.expectRevert(LotteryRoundV3.InvalidState.selector);
        r.withdrawFee(0);
    }

    // ───────────── remainder ─────────────

    function test_remainder_onlyDonations_neverPrizeOrFeeMoney() public {
        LotteryRoundV3 r = _completed(10, 24);
        (address w0,) = _winner(r, 0);
        (address w1,) = _winner(r, 1);
        (address w2,) = _winner(r, 2);
        usdc.mint(address(r), 777); // sent after the draw

        vm.expectRevert(LotteryRoundV3.ClaimWindowOpen.selector);
        r.withdrawRemainder();

        vm.prank(backend);
        r.claimPrizeFor(w0, w0);
        vm.warp(r.claimDeadline());
        vm.expectRevert(LotteryRoundV3.InvalidState.selector);
        r.withdrawRemainder(); // two winners not settled yet

        r.sweepExpired(w1);
        r.sweepExpired(w2);
        r.withdrawRemainder();
        assertEq(usdc.balanceOf(treasury), 777);
        _assertSolvent(r);
        assertEq(usdc.balanceOf(address(r)), r.feeUnpaid() + r.forfeitOwed());

        vm.expectRevert(LotteryRoundV3.NothingToWithdraw.selector);
        r.withdrawRemainder();

        r.withdrawFee(0);
        r.withdrawForfeits();
        assertEq(usdc.balanceOf(address(r)), 0);
    }

    // ───────────── refunds ─────────────

    function test_cancel_refunds_directAndByBackend() public {
        LotteryRoundV3 r = _newRound(0);
        address alice = _wallet(1);
        address tg = _pseudo(555);
        _buy(r, alice, 2);
        _buy(r, tg, 1);

        vm.prank(operator);
        vm.expectRevert(LotteryRoundV3.RoundNotEnded.selector);
        r.cancelRound("x");
        vm.warp(r.roundEndTime());
        vm.prank(operator);
        r.cancelRound("too few");

        // the pause does not stop a person's own refund
        vm.prank(operator);
        r.pause();
        vm.prank(alice);
        r.claimRefund();
        assertEq(usdc.balanceOf(alice), 2 * PRICE);
        vm.prank(alice);
        vm.expectRevert(LotteryRoundV3.AlreadyClaimed.selector);
        r.claimRefund();

        vm.prank(backend);
        vm.expectRevert(LotteryRoundV3.IsPaused.selector);
        r.claimRefundFor(tg, _wallet(9));
        vm.prank(admin);
        r.unpause();

        vm.prank(backend);
        vm.expectRevert(LotteryRoundV3.InvalidAddress.selector);
        r.claimRefundFor(tg, tg); // a pseudo-address cannot receive
        vm.prank(backend);
        r.claimRefundFor(tg, _wallet(9));
        assertEq(usdc.balanceOf(_wallet(9)), PRICE);
        assertEq(usdc.balanceOf(address(r)), 0);

        // a cancelled round has no fee and no prizes
        vm.expectRevert(LotteryRoundV3.InvalidState.selector);
        r.withdrawFee(0);
        assertEq(r.claimDeadline(), 0);
    }

    // ───────────── whole life, solvency after every step ─────────────

    function testFuzz_wholeLife_staysSolvent_endsEmpty(uint256 seed, uint16 tickets, uint8 path) public {
        tickets = uint16(bound(tickets, 5, 30));
        LotteryRoundV3 r = _completed(tickets, seed);
        (address[3] memory w,) = r.getWinners();
        _assertSolvent(r);

        // place 0: backend pays with a 90/10 split, or not at all
        if (path & 1 == 1) {
            uint256 t = r.prizeTotal(w[0]);
            address[] memory to = new address[](2);
            uint256[] memory amt = new uint256[](2);
            to[0] = w[0];
            to[1] = _wallet(9000);
            amt[1] = t / 10;
            amt[0] = t - amt[1];
            if (amt[1] > 0) {
                vm.prank(backend);
                r.payPrize(w[0], to, amt);
            }
        }
        _assertSolvent(r);
        if (path & 2 == 2) r.withdrawFee(0);
        _assertSolvent(r);

        // place 1 claims by himself after the delay
        vm.warp(r.directClaimOpensAt());
        if (path & 4 == 4) {
            vm.prank(w[1]);
            r.claimPrize();
        }
        _assertSolvent(r);

        vm.warp(r.claimDeadline());
        for (uint256 i = 0; i < 3; i++) {
            if (!r.hasClaimed(w[i]) && !r.forfeited(w[i])) r.sweepExpired(w[i]);
            _assertSolvent(r);
        }
        assertEq(r.prizesOutstanding(), 0);
        if (!r.feePaid(0)) r.withdrawFee(0);
        if (r.forfeitOwed() > 0) r.withdrawForfeits();
        assertEq(usdc.balanceOf(address(r)), 0, "money left behind");
    }
}
