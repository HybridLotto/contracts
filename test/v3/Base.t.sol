// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import "@chainlink/contracts/src/v0.8/vrf/dev/libraries/VRFV2PlusClient.sol";
import {LotteryFactoryV3} from "../../src/v3/LotteryFactoryV3.sol";
import {LotteryRoundV3} from "../../src/v3/LotteryRoundV3.sol";
import {RoundDeployerV1} from "../../src/v3/RoundDeployerV1.sol";
import {RoundConfigV1, RoundConfigLib} from "../../src/v3/RoundConfigV1.sol";

/// @dev USDC with Circle's blacklist: a transfer to or from a listed address reverts.
contract UsdcMock is ERC20 {
    mapping(address => bool) public blacklisted;

    constructor() ERC20("USD Coin", "USDC") {}

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function setBlacklisted(address who, bool on) external {
        blacklisted[who] = on;
    }

    function _update(address from, address to, uint256 value) internal override {
        require(!blacklisted[from] && !blacklisted[to], "blacklisted");
        super._update(from, to, value);
    }
}

contract CoordinatorMock {
    uint256 public lastRequestId;
    uint32 public lastGasLimit;

    function requestRandomWords(VRFV2PlusClient.RandomWordsRequest calldata req) external returns (uint256) {
        lastRequestId++;
        lastGasLimit = req.callbackGasLimit;
        return lastRequestId;
    }

    /// @dev Like the real coordinator: the callback gets exactly the gas the round asked for.
    function fulfill(address consumer, uint256 requestId, uint256[] memory words) external returns (bool ok) {
        (ok,) = consumer.call{gas: lastGasLimit}(
            abi.encodeWithSignature("rawFulfillRandomWords(uint256,uint256[])", requestId, words)
        );
    }
}

abstract contract V3Base is Test {
    UsdcMock usdc;
    CoordinatorMock coordinator;
    LotteryFactoryV3 factory;
    RoundDeployerV1 deployer;

    address admin = makeAddr("adminSafe");
    address operator = makeAddr("operator");
    address backend = makeAddr("backend");
    address treasury = makeAddr("treasury");
    address forfeitTo = makeAddr("forfeitTo");
    address stranger = makeAddr("stranger");

    uint256 constant PRICE = 3_000_000;
    bytes32 constant OPERATOR_ROLE = keccak256("OPERATOR_ROLE");
    bytes32 constant BACKEND_ROLE = keccak256("BACKEND_ROLE");

    function setUp() public virtual {
        vm.warp(1_760_000_000);
        usdc = new UsdcMock();
        coordinator = new CoordinatorMock();
        factory = new LotteryFactoryV3(admin);
        deployer = new RoundDeployerV1(address(factory));

        vm.startPrank(admin);
        factory.proposeDeployer(1, address(deployer));
        factory.activateDeployer(1);
        factory.createLine("main", admin, operator, 1, abi.encode(_cfg()), 0);
        vm.stopPrank();

        usdc.mint(backend, 1_000_000e6);
    }

    function _cfg() internal view returns (RoundConfigV1 memory c) {
        c.usdc = address(usdc);
        c.operator = operator;
        c.backend = backend;
        c.feeRecipients = new address[](1);
        c.feeRecipients[0] = treasury;
        c.feeSharesBps = new uint16[](1);
        c.feeSharesBps[0] = 10000;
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
        c.subscriptionId = 77;
        c.keyHash = bytes32(uint256(1));
        c.callbackGasLimit = 500_000;
    }

    function _newRound(uint256 lineId) internal returns (LotteryRoundV3 r) {
        address lineOp = factory.getLine(lineId).lineOperator;
        vm.prank(lineOp);
        r = LotteryRoundV3(factory.createRound(lineId));
        address be = r.config().backend;
        vm.prank(be);
        usdc.approve(address(r), type(uint256).max);
    }

    /// @dev A real wallet: any address above the pseudo range.
    function _wallet(uint256 i) internal pure returns (address) {
        return address(uint160(uint256(keccak256(abi.encode("wallet", i)))));
    }

    /// @dev A Stars buyer on chain: 0x + 26 zero hex digits + chat id.
    function _pseudo(uint256 chatId) internal pure returns (address) {
        return address(uint160(chatId));
    }

    function _buy(LotteryRoundV3 r, address participant, uint256 count) internal {
        vm.prank(r.config().backend);
        r.buyTicketFor(participant, count);
    }

    function _buyMany(LotteryRoundV3 r, uint256 n) internal {
        for (uint256 i = 0; i < n; i++) {
            _buy(r, _wallet(i), 1);
        }
    }

    function _draw(LotteryRoundV3 r, uint256 seed) internal {
        vm.warp(r.roundEndTime());
        vm.prank(r.config().operator);
        r.initiateDraw();
        uint256[] memory words = new uint256[](3);
        words[0] = uint256(keccak256(abi.encode(seed, 0)));
        words[1] = uint256(keccak256(abi.encode(seed, 1)));
        words[2] = uint256(keccak256(abi.encode(seed, 2)));
        assertTrue(coordinator.fulfill(address(r), r.vrfRequestId(), words), "callback failed");
    }

    function _completed(uint256 tickets, uint256 seed) internal returns (LotteryRoundV3 r) {
        r = _newRound(0);
        _buyMany(r, tickets);
        _draw(r, seed);
    }

    /// @dev §4.6: the balance always covers what is still owed out.
    function _assertSolvent(LotteryRoundV3 r) internal view {
        assertGe(
            usdc.balanceOf(address(r)),
            r.prizesOutstanding() + r.feeUnpaid() + r.forfeitOwed(),
            "balance below obligations"
        );
    }

    function _one(address a) internal pure returns (address[] memory arr) {
        arr = new address[](1);
        arr[0] = a;
    }

    function _one(uint256 a) internal pure returns (uint256[] memory arr) {
        arr = new uint256[](1);
        arr[0] = a;
    }
}
