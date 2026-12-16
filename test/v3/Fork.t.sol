// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {LotteryFactoryV3} from "../../src/v3/LotteryFactoryV3.sol";
import {LotteryRoundV3} from "../../src/v3/LotteryRoundV3.sol";
import {RoundDeployerV1} from "../../src/v3/RoundDeployerV1.sol";
import {RoundConfigV1} from "../../src/v3/RoundConfigV1.sol";
import {CoordinatorMock} from "./Base.t.sol";

interface ICircleUsdc is IERC20 {
    function blacklister() external view returns (address);
    function blacklist(address account) external;
    function isBlacklisted(address account) external view returns (bool);
}

/// @notice The same round against the real USDC on a fork of Polygon mainnet:
///         real transfer costs, the real proxy, Circle's real blacklist.
///         VRF is still the mock: a real request needs a funded subscription.
/// @dev Skipped unless POLYGON_RPC_URL is set:
///      POLYGON_RPC_URL=https://polygon-bor-rpc.publicnode.com forge test --match-path test/v3/Fork.t.sol -vv
contract ForkV3Test is Test {
    ICircleUsdc constant USDC = ICircleUsdc(0x3c499c542cEF5E3811e1192ce70d8cC03d5c3359);
    address constant VRF_COORDINATOR = 0xec0Ed46f36576541C75739E915ADbCb3DE24bD77;
    uint256 constant PRICE = 3_000_000;

    LotteryFactoryV3 factory;
    RoundDeployerV1 deployer;
    CoordinatorMock coordinator;

    address admin = makeAddr("adminSafe");
    address operator = makeAddr("operator");
    address backend = makeAddr("backend");
    address treasury = makeAddr("treasury");
    address partner = makeAddr("partner");
    address forfeitTo = makeAddr("forfeitTo");

    function setUp() public {
        string memory rpc = vm.envOr("POLYGON_RPC_URL", string(""));
        if (bytes(rpc).length == 0) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork(rpc);
        assertGt(address(USDC).code.length, 0, "USDC not found: wrong network?");
        assertGt(VRF_COORDINATOR.code.length, 0, "VRF coordinator not found");

        coordinator = new CoordinatorMock();
        factory = new LotteryFactoryV3(admin);
        deployer = new RoundDeployerV1(address(factory));
        vm.startPrank(admin);
        factory.proposeDeployer(1, address(deployer));
        factory.activateDeployer(1);
        factory.createLine("main", admin, operator, 1, abi.encode(_cfg()), 0);
        vm.stopPrank();
        deal(address(USDC), backend, 100_000e6);
    }

    function _cfg() internal view returns (RoundConfigV1 memory c) {
        c.usdc = address(USDC);
        c.operator = operator;
        c.backend = backend;
        c.feeRecipients = new address[](2);
        c.feeRecipients[0] = treasury;
        c.feeRecipients[1] = partner;
        c.feeSharesBps = new uint16[](2);
        c.feeSharesBps[0] = 8000;
        c.feeSharesBps[1] = 2000;
        c.forfeitRecipient = forfeitTo;
        c.ticketPrice = PRICE;
        c.platformFeeBps = 1500;
        c.prizeSharesBps = [uint16(6500), 2500, 1000];
        c.minParticipants = 5;
        c.maxParticipants = 10000;
        c.roundDuration = 24 hours;
        c.directClaimDelay = 24 hours;
        c.claimWindow = 15 days;
        c.vrfCoordinator = address(coordinator);
        c.subscriptionId = 1;
        c.keyHash = bytes32(uint256(1));
        c.callbackGasLimit = 350_000; // the lowest the settings allow
    }

    function _wallet(uint256 i) internal pure returns (address) {
        return address(uint160(uint256(keccak256(abi.encode("forkWallet", i)))));
    }

    function _round(uint256 tickets) internal returns (LotteryRoundV3 r) {
        vm.prank(operator);
        r = LotteryRoundV3(factory.createRound(0));
        vm.startPrank(backend);
        USDC.approve(address(r), type(uint256).max);
        for (uint256 i = 0; i < tickets; i++) {
            r.buyTicketFor(_wallet(i), 1);
        }
        vm.stopPrank();
    }

    function _draw(LotteryRoundV3 r) internal {
        vm.warp(r.roundEndTime());
        vm.prank(operator);
        r.initiateDraw();
        uint256[] memory words = new uint256[](3);
        words[0] = 11;
        words[1] = 22;
        words[2] = 33;
        // the callback gets exactly callbackGasLimit, as from the real coordinator
        assertTrue(coordinator.fulfill(address(r), r.vrfRequestId(), words), "callback out of gas with real USDC");
    }

    function testFork_wholeRound_realUsdc() public {
        LotteryRoundV3 r = _round(10);
        _draw(r);
        (address[3] memory w, uint256[3] memory p) = r.getWinners();
        assertEq(r.feeOwed() + p[0] + p[1] + p[2], 10 * PRICE);

        // 1st place: backend pays 90/10 in one transaction
        address referrer = _wallet(900);
        address[] memory to = new address[](2);
        uint256[] memory amt = new uint256[](2);
        to[0] = w[0];
        to[1] = referrer;
        amt[1] = p[0] / 10;
        amt[0] = p[0] - amt[1];
        vm.prank(backend);
        r.payPrize(w[0], to, amt);
        assertEq(USDC.balanceOf(w[0]), amt[0]);
        assertEq(USDC.balanceOf(referrer), amt[1]);

        // 2nd place: claims by himself once the delay has passed
        vm.warp(r.directClaimOpensAt());
        vm.prank(w[1]);
        r.claimPrize();
        assertEq(USDC.balanceOf(w[1]), p[1]);

        // 3rd place: nobody came; forfeited after the window
        vm.warp(r.claimDeadline());
        r.sweepExpired(w[2]);
        r.withdrawForfeits();
        assertEq(USDC.balanceOf(forfeitTo), p[2]);

        r.withdrawFee(0);
        r.withdrawFee(1);
        assertEq(USDC.balanceOf(treasury) + USDC.balanceOf(partner), r.feeOwed());
        assertEq(USDC.balanceOf(address(r)), 0, "money left in the round");
    }

    function testFork_callbackFitsGas_fullRound_realUsdc() public {
        vm.prank(operator);
        LotteryRoundV3 r = LotteryRoundV3(factory.createRound(0));
        vm.startPrank(backend);
        USDC.approve(address(r), type(uint256).max);
        for (uint256 i = 0; i < 100; i++) {
            r.buyTicketFor(_wallet(i), 100);
        }
        vm.stopPrank();
        assertEq(r.getParticipantCount(), 10000);
        _draw(r);
    }

    function testFork_circleBlacklist_holdsOnlyItsOwnShare() public {
        LotteryRoundV3 r = _round(5);
        _draw(r);
        (address[3] memory w, uint256[3] memory p) = r.getWinners();

        vm.prank(USDC.blacklister());
        USDC.blacklist(partner);
        assertTrue(USDC.isBlacklisted(partner));

        vm.expectRevert();
        r.withdrawFee(1);
        r.withdrawFee(0); // the treasury's share is not held up
        assertEq(USDC.balanceOf(treasury), r.feeShare(0));

        // a prize share to a blacklisted address reverts whole; the prize stays payable
        address[] memory to = new address[](2);
        uint256[] memory amt = new uint256[](2);
        to[0] = w[0];
        to[1] = partner;
        amt[0] = p[0] - 1;
        amt[1] = 1;
        vm.prank(backend);
        vm.expectRevert();
        r.payPrize(w[0], to, amt);
        assertFalse(r.hasClaimed(w[0]));
        vm.prank(backend);
        r.claimPrizeFor(w[0], w[0]);
        assertEq(USDC.balanceOf(w[0]), p[0]);

        // the blacklisted recipient moves his payout address himself
        vm.prank(partner);
        r.setFeePayout(1, _wallet(901));
        r.withdrawFee(1);
        assertEq(USDC.balanceOf(_wallet(901)), r.feeShare(1));
    }
}
