// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "./Base.t.sol";
import {IRoundDeployer} from "../../src/v3/IRoundDeployer.sol";

/// @dev A blueprint that hands back whatever address it was told to.
contract LyingDeployer is IRoundDeployer {
    address public toReturn;

    function set(address a) external {
        toReturn = a;
    }

    function validate(bytes calldata) external pure {}

    function deploy(uint256, address, bytes calldata) external view returns (address) {
        return toReturn;
    }
}

/// @dev A blueprint that builds a real round but for the wrong line / admin / settings.
contract TwistingDeployer is IRoundDeployer {
    address public immutable factory;
    uint8 public mode;
    bytes public otherCfg;
    address public otherAdmin;

    constructor(address f) {
        factory = f;
    }

    function set(uint8 m, bytes calldata cfg, address a) external {
        mode = m;
        otherCfg = cfg;
        otherAdmin = a;
    }

    function validate(bytes calldata) external pure {}

    function deploy(uint256 lineId, address admin, bytes calldata cfgData) external returns (address) {
        if (mode == 1) return address(new LotteryRoundV3(factory, lineId + 1, admin, cfgData));
        if (mode == 2) return address(new LotteryRoundV3(factory, lineId, otherAdmin, cfgData));
        if (mode == 3) return address(new LotteryRoundV3(factory, lineId, admin, otherCfg));
        if (mode == 4) return address(new LotteryRoundV3(address(this), lineId, admin, cfgData));
        return address(new LotteryRoundV3(factory, lineId, admin, cfgData));
    }
}

contract FactoryV3Test is V3Base {
    address partnerOp = makeAddr("partnerOperator");
    address partnerBackend = makeAddr("partnerBackend");
    address partnerTreasury = makeAddr("partnerTreasury");
    address partnerAdmin = makeAddr("jointSafe");

    function _partnerCfg() internal view returns (RoundConfigV1 memory c) {
        c = _cfg();
        c.operator = partnerOp;
        c.backend = partnerBackend;
        c.feeRecipients = new address[](2);
        c.feeRecipients[0] = partnerTreasury;
        c.feeRecipients[1] = treasury; // our royalty
        c.feeSharesBps = new uint16[](2);
        c.feeSharesBps[0] = 8000;
        c.feeSharesBps[1] = 2000;
        c.ticketPrice = 1_000_000;
    }

    function _partnerLine() internal returns (uint256 id) {
        vm.prank(admin);
        id = factory.createLine("brazil", partnerAdmin, partnerOp, 1, abi.encode(_partnerCfg()), 48 hours);
        usdc.mint(partnerBackend, 1_000_000e6);
    }

    // ───────────── registry, line 0 compatibility ─────────────

    function test_line0_underV2Names() public {
        assertEq(factory.currentRound(), address(0));
        vm.expectRevert(LotteryFactoryV3.NoActiveRound.selector);
        factory.getCurrentRoundInfo();

        vm.prank(operator);
        address r = factory.createRound(); // the V2 runbook call
        assertEq(factory.currentRound(), r);
        assertEq(factory.currentRoundOf(0), r);
        assertEq(factory.allRounds(0), r);
        assertEq(factory.getRoundCount(), 1);
        assertTrue(factory.isValidRound(r));
        assertEq(factory.lineOf(r), 0);
        assertEq(factory.versionOf(r), 1);
        assertEq(factory.roundsOfLine(0, 0), r);
        assertEq(factory.roundCountOf(0), 1);

        (address a, uint256 count, uint256 left, uint8 state) = factory.getCurrentRoundInfo();
        assertEq(a, r);
        assertEq(count, 0);
        assertEq(left, 24 hours);
        assertEq(state, 0);
    }

    function test_createRound_onlyLineOperatorOrAdmin() public {
        vm.prank(stranger);
        vm.expectRevert(LotteryFactoryV3.NotAuthorized.selector);
        factory.createRound(0);
        vm.prank(backend);
        vm.expectRevert(LotteryFactoryV3.NotAuthorized.selector);
        factory.createRound(0);
        vm.prank(admin);
        factory.createRound(0);
        vm.prank(operator);
        vm.expectRevert(LotteryFactoryV3.RoundStillActive.selector);
        factory.createRound(0);
        vm.prank(operator);
        vm.expectRevert(LotteryFactoryV3.UnknownLine.selector);
        factory.createRound(5);
    }

    function test_nextRound_onlyAfterCurrentEnds() public {
        LotteryRoundV3 r = _newRound(0);
        _buyMany(r, 5);
        vm.warp(r.roundEndTime());
        vm.prank(operator);
        factory.initiateDraw(0); // through the factory, which holds OPERATOR on the round
        assertEq(uint8(r.state()), 1);
        vm.prank(operator);
        vm.expectRevert(LotteryFactoryV3.RoundStillActive.selector);
        factory.createRound(0);

        uint256[] memory words = new uint256[](3);
        words[1] = 1;
        words[2] = 2;
        assertTrue(coordinator.fulfill(address(r), r.vrfRequestId(), words));
        vm.prank(operator);
        address next = factory.createRound(0);
        assertEq(factory.currentRound(), next);
        assertEq(factory.roundCountOf(0), 2);
    }

    function test_cancelThroughFactory() public {
        LotteryRoundV3 r = _newRound(0);
        vm.warp(r.roundEndTime());
        vm.prank(stranger);
        vm.expectRevert(LotteryFactoryV3.NotAuthorized.selector);
        factory.cancelRound(0, "x");
        vm.prank(operator);
        factory.cancelRound(0, "nobody came");
        assertEq(uint8(r.state()), 3);
    }

    // ───────────── lines are independent ─────────────

    function test_twoLines_runInParallel_withOwnSettings() public {
        uint256 br = _partnerLine();
        assertEq(br, 1);
        assertEq(factory.lineCount(), 2);

        LotteryRoundV3 ours = _newRound(0);
        LotteryRoundV3 theirs = _newRound(br);
        assertEq(theirs.lineId(), 1);
        assertEq(theirs.TICKET_PRICE(), 1_000_000);
        assertEq(ours.TICKET_PRICE(), PRICE);
        assertTrue(theirs.hasRole(0x00, partnerAdmin));
        assertFalse(theirs.hasRole(0x00, admin));
        assertFalse(theirs.hasRole(OPERATOR_ROLE, operator));
        assertFalse(theirs.hasRole(BACKEND_ROLE, backend));

        assertEq(factory.currentRound(), address(ours), "currentRound() is line 0 only");
        assertEq(factory.currentRoundOf(br), address(theirs));
        assertEq(factory.lineOf(address(theirs)), br);
        assertEq(factory.roundsOfLine(br, 0), address(theirs));
        assertEq(factory.roundCountOf(0), 1);
        assertEq(factory.getRoundCount(), 2);

        // their round plays out and splits its fee: 80% theirs, 20% ours
        for (uint256 i = 0; i < 5; i++) {
            vm.prank(partnerBackend);
            theirs.buyTicketFor(_wallet(i), 2);
        }
        _draw(theirs, 31);
        theirs.withdrawFee(0);
        theirs.withdrawFee(1);
        uint256 fee = 10 * 1_000_000 * 1500 / 10000;
        assertEq(usdc.balanceOf(treasury), fee * 2000 / 10000);
        assertEq(usdc.balanceOf(partnerTreasury), fee - fee * 2000 / 10000);
        assertEq(uint8(ours.state()), 0, "our round untouched");
    }

    /// A stolen key of one line can do nothing on another.
    function test_operatorOfOneLine_cannotActOnAnother() public {
        uint256 br = _partnerLine();
        LotteryRoundV3 ours = _newRound(0);
        LotteryRoundV3 theirs = _newRound(br);
        vm.warp(ours.roundEndTime());

        vm.startPrank(operator); // our hot key
        vm.expectRevert(LotteryFactoryV3.NotAuthorized.selector);
        factory.cancelRound(br, "grief");
        vm.expectRevert(LotteryFactoryV3.NotAuthorized.selector);
        factory.initiateDraw(br);
        vm.expectRevert(LotteryFactoryV3.NotAuthorized.selector);
        factory.createRound(br);
        vm.expectRevert();
        theirs.cancelRound("grief");
        vm.expectRevert(LotteryRoundV3.NotAuthorized.selector);
        theirs.pause();
        vm.stopPrank();

        vm.startPrank(partnerOp);
        vm.expectRevert(LotteryFactoryV3.NotAuthorized.selector);
        factory.cancelRound(0, "grief");
        vm.expectRevert(LotteryFactoryV3.NotAuthorized.selector);
        factory.createRound(0);
        vm.expectRevert();
        ours.cancelRound("grief");
        vm.stopPrank();
    }

    function test_inactiveLine_noNewRounds_liveRoundPlaysOut() public {
        LotteryRoundV3 r = _newRound(0);
        _buyMany(r, 5);
        vm.startPrank(admin);
        factory.setLineActive(0, false);
        factory.pause(); // and the factory itself paused
        vm.stopPrank();

        vm.warp(r.roundEndTime());
        vm.prank(operator);
        factory.initiateDraw(0);
        uint256[] memory words = new uint256[](3);
        words[1] = 1;
        words[2] = 2;
        assertTrue(coordinator.fulfill(address(r), r.vrfRequestId(), words));
        (address[3] memory w,) = r.getWinners();
        vm.prank(backend);
        r.claimPrizeFor(w[0], w[0]);

        vm.prank(operator);
        vm.expectRevert(); // factory paused
        factory.createRound(0);
        vm.prank(admin);
        factory.unpause();
        vm.prank(operator);
        vm.expectRevert(LotteryFactoryV3.LineInactive.selector);
        factory.createRound(0);
        vm.prank(admin);
        factory.setLineActive(0, true);
        vm.prank(operator);
        factory.createRound(0);
    }

    // ───────────── settings of a line ─────────────

    function test_ownLine_updateAppliesAtOnce_liveRoundKeepsItsSettings() public {
        LotteryRoundV3 live = _newRound(0);
        RoundConfigV1 memory c = _cfg();
        c.ticketPrice = 5_000_000;
        c.platformFeeBps = 2000;
        vm.prank(admin);
        factory.proposeLineUpdate(0, admin, operator, 1, abi.encode(c));
        assertFalse(factory.getPendingUpdate(0).exists);

        assertEq(live.TICKET_PRICE(), PRICE, "a created round never changes");
        assertEq(live.config().platformFeeBps, 1500);

        vm.warp(live.roundEndTime());
        vm.prank(operator);
        factory.cancelRound(0, "next");
        LotteryRoundV3 next = _newRound(0);
        assertEq(next.TICKET_PRICE(), 5_000_000);
        assertEq(next.config().platformFeeBps, 2000);
    }

    /// We cannot redirect a partner's share overnight.
    function test_partnerLine_updateWaitsForItsDelay() public {
        uint256 br = _partnerLine();
        RoundConfigV1 memory c = _partnerCfg();
        c.feeSharesBps[0] = 1000;
        c.feeSharesBps[1] = 9000;

        vm.prank(admin);
        factory.proposeLineUpdate(br, partnerAdmin, partnerOp, 1, abi.encode(c));
        assertTrue(factory.getPendingUpdate(br).exists);

        LotteryRoundV3 r1 = _newRound(br);
        assertEq(r1.config().feeSharesBps[0], 8000, "still the old split");

        vm.prank(admin);
        vm.expectRevert(LotteryFactoryV3.TooEarly.selector);
        factory.applyLineUpdate(br);
        vm.warp(block.timestamp + 48 hours - 1);
        vm.prank(admin);
        vm.expectRevert(LotteryFactoryV3.TooEarly.selector);
        factory.applyLineUpdate(br);
        vm.warp(block.timestamp + 1);
        vm.prank(stranger);
        vm.expectRevert();
        factory.applyLineUpdate(br);
        vm.prank(admin);
        factory.applyLineUpdate(br);

        assertEq(r1.config().feeSharesBps[0], 8000, "the live round is not touched");
        assertEq(abi.decode(factory.getLine(br).cfgData, (RoundConfigV1)).feeSharesBps[0], 1000);
    }

    function test_cancelLineUpdate() public {
        uint256 br = _partnerLine();
        vm.startPrank(admin);
        vm.expectRevert(LotteryFactoryV3.NothingProposed.selector);
        factory.cancelLineUpdate(br);
        factory.proposeLineUpdate(br, partnerAdmin, partnerOp, 1, abi.encode(_partnerCfg()));
        factory.cancelLineUpdate(br);
        vm.warp(block.timestamp + 3 days);
        vm.expectRevert(LotteryFactoryV3.NothingProposed.selector);
        factory.applyLineUpdate(br);
        vm.stopPrank();
    }

    function test_onlyAdmin_managesLinesAndBlueprints() public {
        bytes memory cfg = abi.encode(_cfg());
        address[3] memory callers = [operator, backend, stranger];
        for (uint256 i = 0; i < callers.length; i++) {
            vm.startPrank(callers[i]);
            vm.expectRevert();
            factory.createLine("x", admin, operator, 1, cfg, 0);
            vm.expectRevert();
            factory.proposeLineUpdate(0, admin, callers[i], 1, cfg);
            vm.expectRevert();
            factory.setLineActive(0, false);
            vm.expectRevert();
            factory.setLineAutomation(0, true, true);
            vm.expectRevert();
            factory.proposeDeployer(2, address(deployer));
            vm.expectRevert();
            factory.pause();
            vm.stopPrank();
        }
    }

    function test_badSettings_areRefused_whenProposed() public {
        vm.startPrank(admin);
        RoundConfigV1 memory c = _cfg();
        c.minParticipants = 2; // three distinct tickets would not exist
        vm.expectRevert(abi.encodeWithSelector(RoundConfigLib.BadConfig.selector, uint8(6)));
        factory.proposeLineUpdate(0, admin, operator, 1, abi.encode(c));

        c = _cfg();
        c.prizeSharesBps = [uint16(6500), 2500, 999];
        vm.expectRevert(abi.encodeWithSelector(RoundConfigLib.BadConfig.selector, uint8(5)));
        factory.proposeLineUpdate(0, admin, operator, 1, abi.encode(c));

        c = _cfg();
        c.platformFeeBps = 3001;
        vm.expectRevert(abi.encodeWithSelector(RoundConfigLib.BadConfig.selector, uint8(4)));
        factory.proposeLineUpdate(0, admin, operator, 1, abi.encode(c));

        c = _cfg();
        c.feeSharesBps[0] = 9999;
        vm.expectRevert(abi.encodeWithSelector(RoundConfigLib.BadConfig.selector, uint8(14)));
        factory.proposeLineUpdate(0, admin, operator, 1, abi.encode(c));

        c = _cfg();
        c.feeRecipients[0] = _pseudo(123456789);
        vm.expectRevert(abi.encodeWithSelector(RoundConfigLib.BadConfig.selector, uint8(13)));
        factory.proposeLineUpdate(0, admin, operator, 1, abi.encode(c));

        c = _cfg();
        c.forfeitRecipient = address(0);
        vm.expectRevert(abi.encodeWithSelector(RoundConfigLib.BadConfig.selector, uint8(16)));
        factory.proposeLineUpdate(0, admin, operator, 1, abi.encode(c));

        c = _cfg();
        c.directClaimDelay = 73 hours;
        vm.expectRevert(abi.encodeWithSelector(RoundConfigLib.BadConfig.selector, uint8(9)));
        factory.proposeLineUpdate(0, admin, operator, 1, abi.encode(c));

        c = _cfg();
        c.claimWindow = 6 days;
        vm.expectRevert(abi.encodeWithSelector(RoundConfigLib.BadConfig.selector, uint8(10)));
        factory.proposeLineUpdate(0, admin, operator, 1, abi.encode(c));

        c = _cfg();
        c.callbackGasLimit = 349_999;
        vm.expectRevert(abi.encodeWithSelector(RoundConfigLib.BadConfig.selector, uint8(11)));
        factory.proposeLineUpdate(0, admin, operator, 1, abi.encode(c));

        c = _cfg();
        c.feeRecipients = new address[](2);
        c.feeRecipients[0] = treasury;
        c.feeRecipients[1] = treasury; // the same recipient twice
        c.feeSharesBps = new uint16[](2);
        c.feeSharesBps[0] = 5000;
        c.feeSharesBps[1] = 5000;
        vm.expectRevert(abi.encodeWithSelector(RoundConfigLib.BadConfig.selector, uint8(15)));
        factory.proposeLineUpdate(0, admin, operator, 1, abi.encode(c));

        vm.expectRevert(); // not a config at all
        factory.proposeLineUpdate(0, admin, operator, 1, hex"1234");

        vm.expectRevert(LotteryFactoryV3.UnknownBlueprint.selector);
        factory.proposeLineUpdate(0, admin, operator, 9, abi.encode(_cfg()));
        vm.expectRevert(LotteryFactoryV3.InvalidAddress.selector);
        factory.proposeLineUpdate(0, address(0), operator, 1, abi.encode(_cfg()));
        vm.expectRevert(LotteryFactoryV3.BadDelay.selector);
        factory.createLine("x", admin, operator, 1, abi.encode(_cfg()), 8 days);
        vm.stopPrank();
    }

    // ───────────── blueprints ─────────────

    function test_secondBlueprint_waits48h_linesSwitchOneByOne() public {
        uint256 br = _partnerLine();
        RoundDeployerV1 v2 = new RoundDeployerV1(address(factory));

        vm.startPrank(admin);
        vm.expectRevert(LotteryFactoryV3.VersionTaken.selector);
        factory.proposeDeployer(1, address(v2)); // an existing version never changes
        vm.expectRevert(LotteryFactoryV3.VersionTaken.selector);
        factory.proposeDeployer(0, address(v2));
        vm.expectRevert(LotteryFactoryV3.InvalidAddress.selector);
        factory.proposeDeployer(2, stranger); // not a contract

        factory.proposeDeployer(2, address(v2));
        vm.expectRevert(LotteryFactoryV3.TooEarly.selector);
        factory.activateDeployer(2);
        vm.expectRevert(LotteryFactoryV3.UnknownBlueprint.selector);
        factory.proposeLineUpdate(0, admin, operator, 2, abi.encode(_cfg()));

        vm.warp(block.timestamp + 48 hours - 1);
        vm.expectRevert(LotteryFactoryV3.TooEarly.selector);
        factory.activateDeployer(2);
        vm.warp(block.timestamp + 1);
        factory.activateDeployer(2);
        assertEq(factory.deployerOf(2), address(v2));
        assertEq(factory.deployerOf(1), address(deployer));

        // only line 0 moves to the new blueprint
        factory.proposeLineUpdate(0, admin, operator, 2, abi.encode(_cfg()));
        vm.stopPrank();

        LotteryRoundV3 ours = _newRound(0);
        LotteryRoundV3 theirs = _newRound(br);
        assertEq(factory.versionOf(address(ours)), 2);
        assertEq(factory.versionOf(address(theirs)), 1);
        assertEq(ours.owner(), address(v2));
        assertEq(theirs.owner(), address(deployer));
    }

    function test_cancelDeployerProposal() public {
        RoundDeployerV1 v2 = new RoundDeployerV1(address(factory));
        vm.startPrank(admin);
        factory.proposeDeployer(2, address(v2));
        factory.cancelDeployerProposal(2);
        vm.warp(block.timestamp + 3 days);
        vm.expectRevert(LotteryFactoryV3.NothingProposed.selector);
        factory.activateDeployer(2);
        vm.stopPrank();
    }

    function test_deployer_onlyFactoryMayDeploy() public {
        vm.prank(stranger);
        vm.expectRevert(RoundDeployerV1.OnlyFactory.selector);
        deployer.deploy(0, stranger, abi.encode(_cfg()));
    }

    /// What a blueprint returns is checked before it enters the registry.
    function test_factory_rejectsWhatABadBlueprintReturns() public {
        LyingDeployer liar = new LyingDeployer();
        TwistingDeployer twister = new TwistingDeployer(address(factory));
        LotteryRoundV3 genuine = _newRound(0);
        vm.warp(genuine.roundEndTime());
        vm.prank(operator);
        factory.cancelRound(0, "make room");

        vm.startPrank(admin);
        factory.proposeDeployer(2, address(liar));
        factory.proposeDeployer(3, address(twister));
        vm.warp(block.timestamp + 48 hours);
        factory.activateDeployer(2);
        factory.activateDeployer(3);
        factory.proposeLineUpdate(0, admin, operator, 2, abi.encode(_cfg()));
        vm.stopPrank();

        liar.set(stranger); // no code
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(LotteryFactoryV3.BadRound.selector, uint8(1)));
        factory.createRound(0);

        liar.set(address(genuine)); // a round already registered
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(LotteryFactoryV3.BadRound.selector, uint8(1)));
        factory.createRound(0);

        vm.prank(admin);
        factory.proposeLineUpdate(0, admin, operator, 3, abi.encode(_cfg()));
        RoundConfigV1 memory other = _cfg();
        other.feeRecipients[0] = stranger;

        uint8[4] memory modes = [1, 2, 3, 4];
        uint8[4] memory codes = [3, 5, 4, 2];
        for (uint256 i = 0; i < 4; i++) {
            twister.set(modes[i], abi.encode(other), stranger);
            vm.prank(operator);
            vm.expectRevert(abi.encodeWithSelector(LotteryFactoryV3.BadRound.selector, codes[i]));
            factory.createRound(0);
        }
        assertEq(factory.getRoundCount(), 1, "nothing bad was registered");

        twister.set(0, "", address(0)); // an honest build passes
        vm.prank(operator);
        factory.createRound(0);
        assertEq(factory.getRoundCount(), 2);
    }

    // ───────────── automation ─────────────

    function test_automation_offByDefault() public {
        LotteryRoundV3 r = _newRound(0);
        _buyMany(r, 5);
        vm.warp(r.roundEndTime());
        (bool needed,) = factory.checkUpkeep(abi.encode(uint256(0)));
        assertFalse(needed);
        vm.expectRevert(LotteryFactoryV3.NothingToDo.selector);
        factory.performUpkeep(abi.encode(uint256(0), uint8(1)));
    }

    function test_automation_drawsWhenDue_usesRoundsOwnMinimum() public {
        vm.prank(admin);
        factory.setLineAutomation(0, true, false);
        LotteryRoundV3 r = _newRound(0);
        _buyMany(r, 4);
        vm.warp(r.roundEndTime());
        (bool needed, bytes memory cancelData) = factory.checkUpkeep(abi.encode(uint256(0)));
        assertTrue(needed, "ended below the minimum: it can only be cancelled");
        vm.expectRevert(LotteryFactoryV3.NothingToDo.selector);
        factory.performUpkeep(abi.encode(uint256(0), uint8(2))); // a new round is not what is due
        vm.prank(stranger);
        factory.performUpkeep(cancelData);
        assertEq(uint8(r.state()), 3);
        LotteryRoundV3 r2 = _newRound(0);
        _buyMany(r2, 5);
        (needed,) = factory.checkUpkeep(abi.encode(uint256(0)));
        assertFalse(needed, "not ended yet");
        vm.warp(r2.roundEndTime());
        bytes memory data;
        (needed, data) = factory.checkUpkeep(abi.encode(uint256(0)));
        assertTrue(needed);
        vm.prank(stranger); // anyone may perform; the factory recomputes what is due
        factory.performUpkeep(data);
        assertEq(uint8(r2.state()), 1);
    }

    function test_automation_cannotBeSteeredByCaller() public {
        uint256 br = _partnerLine();
        vm.prank(admin);
        factory.setLineAutomation(0, true, false); // autoCreate off
        LotteryRoundV3 r = _completed(5, 40);
        _newRound(br);

        vm.startPrank(stranger);
        vm.expectRevert(LotteryFactoryV3.NothingToDo.selector);
        factory.performUpkeep(abi.encode(uint256(0), uint8(2))); // no autoCreate on line 0
        vm.expectRevert(LotteryFactoryV3.NothingToDo.selector);
        factory.performUpkeep(abi.encode(br, uint8(2))); // automation off on the partner line
        vm.expectRevert();
        factory.performUpkeep(hex"1234"); // not even well-formed
        vm.expectRevert(LotteryFactoryV3.NothingToDo.selector);
        factory.performUpkeep(abi.encode(uint256(99), uint8(1))); // no such line
        vm.expectRevert(LotteryFactoryV3.NothingToDo.selector);
        factory.performUpkeep(abi.encode(uint256(0), uint8(1))); // already drawn
        vm.stopPrank();
        assertEq(factory.currentRound(), address(r));

        (bool needed,) = factory.checkUpkeep(hex"00");
        assertFalse(needed);
    }

    function test_automation_autoCreate_respectsLineAndPause() public {
        vm.prank(admin);
        factory.setLineAutomation(0, true, true);
        LotteryRoundV3 r = _completed(5, 41);

        vm.prank(admin);
        factory.setLineActive(0, false);
        (bool needed,) = factory.checkUpkeep(abi.encode(uint256(0)));
        assertFalse(needed);
        vm.startPrank(admin);
        factory.setLineActive(0, true);
        factory.pause();
        vm.stopPrank();
        (needed,) = factory.checkUpkeep(abi.encode(uint256(0)));
        assertFalse(needed);
        vm.expectRevert(LotteryFactoryV3.NothingToDo.selector);
        factory.performUpkeep(abi.encode(uint256(0), uint8(2)));

        vm.prank(admin);
        factory.unpause();
        bytes memory data;
        (needed, data) = factory.checkUpkeep(abi.encode(uint256(0)));
        assertTrue(needed);
        factory.performUpkeep(data);
        assertTrue(factory.currentRound() != address(r));
        assertEq(factory.roundCountOf(0), 2);
    }
}
