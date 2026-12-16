// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/access/AccessControl.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@chainlink/contracts/src/v0.8/vrf/dev/VRFConsumerBaseV2Plus.sol";
import "@chainlink/contracts/src/v0.8/vrf/dev/libraries/VRFV2PlusClient.sol";
import {RoundConfigV1, RoundConfigLib} from "./RoundConfigV1.sol";

/// @title LotteryRoundV3 — one round, blueprint 1
/// @notice Design: docs/V3_FACTORY_DESIGN.md. What differs from V2, in one place:
///   - a prize can be paid in parts to several recipients in one transaction (§4.1);
///   - a winner can claim by himself only after `directClaimDelay` (§4.2);
///   - the claim window is enforced here, and its clock stops while paused (§4.3, §4.4);
///   - the pause stops the backend's paths only, never a person's own exit (§4.3);
///   - nothing is transferred inside the VRF callback (§4.5);
///   - the platform fee is split among recipients, each withdrawn on its own (§4.6);
///   - there is no emergencyWithdraw.
/// @dev The Chainlink owner (ConfirmedOwner) is the deployer contract, which has
///      no way to call anything here. Whoever could call `setCoordinator` could
///      name himself coordinator and choose the winners (§2.3).
contract LotteryRoundV3 is AccessControl, ReentrancyGuard, VRFConsumerBaseV2Plus {
    using SafeERC20 for IERC20;

    bytes32 public constant OPERATOR_ROLE = keccak256("OPERATOR_ROLE");
    bytes32 public constant BACKEND_ROLE = keccak256("BACKEND_ROLE");

    uint256 public constant BPS_DENOMINATOR = 10000;
    uint256 public constant VRF_TIMEOUT = 24 hours;
    uint16 public constant REQUEST_CONFIRMATIONS = 3;
    uint32 public constant NUM_WORDS = 3;
    uint256 public constant MAX_PRIZE_RECIPIENTS = 3;

    /// @dev The order of these values is fixed for every future blueprint (§2.2).
    enum RoundState { OPEN, DRAWING, COMPLETED, CANCELLED }

    IERC20 public immutable usdc;
    address public immutable factory;
    uint256 public immutable lineId;
    bytes32 public immutable configHash;

    RoundConfigV1 private _cfg;

    RoundState public state;
    uint256 public roundEndTime;
    uint256 public vrfRequestTime;
    uint256 public vrfRequestId;
    uint256 public completedTime;

    address[] public participants;
    mapping(address => uint256) public ticketCount;
    mapping(address => bool) public hasClaimedRefund;

    address[3] public winners;
    uint256[3] public prizes;
    mapping(address => bool) public hasClaimed;
    mapping(address => bool) public forfeited;

    // Money still owed out of this contract after the draw. The balance never
    // falls below their sum (§4.6); the tests hold this after every step.
    uint256 public prizesOutstanding;
    uint256 public feeOwed;
    uint256 public feeUnpaid;
    uint256 public forfeitOwed;
    /// @dev In a cancelled round: ticket money not yet refunded.
    uint256 public refundsOutstanding;
    mapping(uint256 => bool) public feePaid;

    // Where each fee share and the forfeits are sent. Starts as the config says;
    // only the recipient himself can move his own address.
    address[] private _feePayout;
    address public forfeitRecipient;

    bool public paused;
    uint256 public pausedAt;
    uint256 public pausedTotal;

    event TicketPurchased(address indexed buyer, address indexed participant, uint256 amount);
    event DrawInitiated(uint256 indexed requestId);
    event WinnersSelected(address[3] winners, uint256[3] prizes);
    event PrizeClaimed(address indexed winner, uint256 amount);
    event PrizeShare(address indexed winner, address indexed recipient, uint256 amount);
    event PrizePaidByBackend(address indexed winner);
    event PrizeClaimedDirect(address indexed winner);
    event PrizeForfeited(address indexed winner, uint256 amount);
    event RefundClaimed(address indexed participant, uint256 amount);
    event RoundCancelled(string reason);
    event FeePaid(uint256 indexed index, address indexed recipient, uint256 amount);
    event ForfeitsWithdrawn(address indexed recipient, uint256 amount);
    event RemainderWithdrawn(address indexed recipient, uint256 amount);
    event FeePayoutChanged(uint256 indexed index, address indexed from, address indexed to);
    event ForfeitPayoutChanged(address indexed from, address indexed to);
    event Paused(address indexed by);
    event Unpaused(address indexed by);

    error InvalidState();
    error RoundEnded();
    error RoundNotEnded();
    error MaxParticipantsReached();
    error MinParticipantsNotMet();
    error AlreadyClaimed();
    error NotWinner();
    error VRFNotTimedOut();
    error InvalidAddress();
    error InvalidAmount();
    error NotAuthorized();
    error IsPaused();
    error DirectClaimNotOpen();
    error ClaimWindowClosed();
    error ClaimWindowOpen();
    error NothingToWithdraw();
    error NothingDue();

    modifier onlyState(RoundState expected) {
        if (state != expected) revert InvalidState();
        _;
    }

    modifier whenNotPaused() {
        if (paused) revert IsPaused();
        _;
    }

    /// @param factory_ and lineId_ and admin_ come from the factory, not from the
    ///        settings: nobody can forge them inside `cfgData` (§2.4).
    /// @param cfgData abi.encode(RoundConfigV1), the very bytes the factory keeps
    ///        for the line; `configHash` is their hash, so the two always agree.
    /// @dev Roles come from the arguments only. msg.sender (the deployer) gets none.
    constructor(address factory_, uint256 lineId_, address admin_, bytes memory cfgData)
        VRFConsumerBaseV2Plus(abi.decode(cfgData, (RoundConfigV1)).vrfCoordinator)
    {
        if (factory_ == address(0) || admin_ == address(0)) revert InvalidAddress();
        RoundConfigV1 memory cfg = abi.decode(cfgData, (RoundConfigV1));
        RoundConfigLib.validate(cfg);
        // What only the round itself can check: its own address is predictable,
        // and money sent to itself would never leave.
        if (cfg.usdc.code.length == 0 || cfg.vrfCoordinator.code.length == 0) revert InvalidAddress();
        if (cfg.forfeitRecipient == address(this)) revert InvalidAddress();

        usdc = IERC20(cfg.usdc);
        factory = factory_;
        lineId = lineId_;
        configHash = keccak256(cfgData);
        _cfg = cfg;

        for (uint256 i = 0; i < cfg.feeRecipients.length; i++) {
            if (cfg.feeRecipients[i] == address(this)) revert InvalidAddress();
            _feePayout.push(cfg.feeRecipients[i]);
        }
        forfeitRecipient = cfg.forfeitRecipient;

        roundEndTime = block.timestamp + cfg.roundDuration;
        state = RoundState.OPEN;

        _grantRole(DEFAULT_ADMIN_ROLE, admin_);
        _grantRole(OPERATOR_ROLE, cfg.operator);
        _grantRole(OPERATOR_ROLE, factory_);
        _grantRole(BACKEND_ROLE, cfg.backend);
    }

    // ───────────────────────── tickets ─────────────────────────

    function buyTicketFor(address _participant, uint256 _ticketCount)
        external
        onlyRole(BACKEND_ROLE)
        onlyState(RoundState.OPEN)
        nonReentrant
        whenNotPaused
    {
        if (_participant == address(0)) revert InvalidAddress();
        if (_ticketCount == 0) revert InvalidAmount();
        if (block.timestamp >= roundEndTime) revert RoundEnded();
        if (participants.length + _ticketCount > _cfg.maxParticipants) revert MaxParticipantsReached();

        usdc.safeTransferFrom(msg.sender, address(this), _cfg.ticketPrice * _ticketCount);

        for (uint256 i = 0; i < _ticketCount; i++) {
            participants.push(_participant);
        }
        ticketCount[_participant] += _ticketCount;

        emit TicketPurchased(msg.sender, _participant, _ticketCount);
    }

    // ───────────────────────── draw ─────────────────────────

    function initiateDraw() external onlyRole(OPERATOR_ROLE) onlyState(RoundState.OPEN) {
        if (block.timestamp < roundEndTime) revert RoundNotEnded();
        if (participants.length < _cfg.minParticipants) revert MinParticipantsNotMet();
        _initiateDraw();
    }

    function _initiateDraw() private {
        state = RoundState.DRAWING;
        vrfRequestTime = block.timestamp;

        vrfRequestId = s_vrfCoordinator.requestRandomWords(
            VRFV2PlusClient.RandomWordsRequest({
                keyHash: _cfg.keyHash,
                subId: _cfg.subscriptionId,
                requestConfirmations: REQUEST_CONFIRMATIONS,
                callbackGasLimit: _cfg.callbackGasLimit,
                numWords: NUM_WORDS,
                extraArgs: VRFV2PlusClient._argsToBytes(VRFV2PlusClient.ExtraArgsV1({nativePayment: false}))
            })
        );

        emit DrawInitiated(vrfRequestId);
    }

    /// @dev No transfer here, on purpose: a recipient that cannot receive must
    ///      never be able to fail a draw. The fee and the prizes are only written down.
    function fulfillRandomWords(uint256 _requestId, uint256[] calldata _randomWords) internal override {
        if (_requestId != vrfRequestId) revert InvalidState();
        if (state != RoundState.DRAWING) revert InvalidState();

        uint256 total = participants.length;
        uint256[3] memory idx;
        for (uint256 p = 0; p < 3; p++) {
            idx[p] = _pick(_randomWords[p], total, idx, p);
            winners[p] = participants[idx[p]];
        }

        uint256 pool = usdc.balanceOf(address(this));
        uint256 fee = (pool * _cfg.platformFeeBps) / BPS_DENOMINATOR;
        uint256 prizePool = pool - fee;

        // The first place takes what rounding leaves: fee + prizes == pool exactly.
        uint256 second = (prizePool * _cfg.prizeSharesBps[1]) / BPS_DENOMINATOR;
        uint256 third = (prizePool * _cfg.prizeSharesBps[2]) / BPS_DENOMINATOR;
        prizes[0] = prizePool - second - third;
        prizes[1] = second;
        prizes[2] = third;

        feeOwed = fee;
        feeUnpaid = fee;
        prizesOutstanding = prizePool;

        state = RoundState.COMPLETED;
        completedTime = block.timestamp;

        emit WinnersSelected(winners, prizes);
    }

    /// @dev A ticket not yet taken, chosen without the bias of "next one after a
    ///      collision". With three or more tickets a free one exists; after 32
    ///      misses (practically never) walk to the next free ticket so that the
    ///      loop has a hard end.
    function _pick(uint256 word, uint256 total, uint256[3] memory taken, uint256 count)
        private
        pure
        returns (uint256 i)
    {
        for (uint256 k = 0; k < 32; k++) {
            i = uint256(keccak256(abi.encode(word, k))) % total;
            if (!_isTaken(i, taken, count)) return i;
        }
        i = word % total;
        while (_isTaken(i, taken, count)) {
            i = (i + 1) % total;
        }
    }

    function _isTaken(uint256 i, uint256[3] memory taken, uint256 count) private pure returns (bool) {
        for (uint256 j = 0; j < count; j++) {
            if (taken[j] == i) return true;
        }
        return false;
    }

    function cancelRound(string calldata reason) external onlyRole(OPERATOR_ROLE) onlyState(RoundState.OPEN) {
        if (block.timestamp < roundEndTime) revert RoundNotEnded();
        _cancel(reason);
    }

    function cancelDueToVRFTimeout() external onlyRole(OPERATOR_ROLE) onlyState(RoundState.DRAWING) {
        if (!vrfTimedOut()) revert VRFNotTimedOut();
        _cancel("VRF timeout");
    }

    /// @notice True once a draw has waited VRF_TIMEOUT without an answer.
    function vrfTimedOut() public view returns (bool) {
        return state == RoundState.DRAWING && block.timestamp >= vrfRequestTime + VRF_TIMEOUT;
    }

    /// @notice Whether the factory's automation has something to do with this
    ///         round: draw it, cancel it because it ended below the minimum and
    ///         can never be drawn, or cancel it because VRF did not answer.
    function automationDue() public view returns (bool) {
        if (state == RoundState.OPEN) return block.timestamp >= roundEndTime;
        return vrfTimedOut();
    }

    /// @notice Do what `automationDue` reported. Called by the factory.
    function automationPerform() external onlyRole(OPERATOR_ROLE) {
        if (!automationDue()) revert NothingDue();
        if (state == RoundState.DRAWING) {
            _cancel("VRF timeout");
        } else if (participants.length >= _cfg.minParticipants) {
            _initiateDraw();
        } else {
            _cancel("below minimum");
        }
    }

    function _cancel(string memory reason) private {
        state = RoundState.CANCELLED;
        completedTime = block.timestamp;
        refundsOutstanding = participants.length * _cfg.ticketPrice;
        emit RoundCancelled(reason);
    }

    // ───────────────────────── prizes ─────────────────────────

    /// @notice Everything `addr` won in this round, over every place it holds. One
    ///         address can hold two or three places: the tickets differ, not the
    ///         people. Does not drop to zero after payment.
    function prizeTotal(address addr) public view returns (uint256 amount) {
        for (uint256 i = 0; i < 3; i++) {
            if (winners[i] == addr) amount += prizes[i];
        }
    }

    /// @notice Pay a prize in parts. The backend names who gets how much; the
    ///         contract knows nothing of referrals and must not (§4.1, R1: a card
    ///         payout and a Telegram winner both need a recipient other than the
    ///         winner's own address).
    function payPrize(address winner, address[] calldata recipients, uint256[] calldata amounts)
        external
        onlyRole(BACKEND_ROLE)
        nonReentrant
        whenNotPaused
    {
        uint256 n = recipients.length;
        if (n == 0 || n > MAX_PRIZE_RECIPIENTS || n != amounts.length) revert InvalidAmount();
        uint256 total = _settle(winner);

        uint256 sum = 0;
        for (uint256 i = 0; i < n; i++) {
            if (!_canReceive(recipients[i])) revert InvalidAddress();
            if (amounts[i] == 0) revert InvalidAmount();
            sum += amounts[i];
        }
        if (sum != total) revert InvalidAmount();

        for (uint256 i = 0; i < n; i++) {
            usdc.safeTransfer(recipients[i], amounts[i]);
            emit PrizeShare(winner, recipients[i], amounts[i]);
        }
        emit PrizeClaimed(winner, total);
        emit PrizePaidByBackend(winner);
    }

    /// @notice The whole prize to one recipient: `payPrize` with a single share.
    function claimPrizeFor(address winner, address recipient)
        external
        onlyRole(BACKEND_ROLE)
        nonReentrant
        whenNotPaused
    {
        if (!_canReceive(recipient)) revert InvalidAddress();
        uint256 total = _settle(winner);
        usdc.safeTransfer(recipient, total);
        emit PrizeShare(winner, recipient, total);
        emit PrizeClaimed(winner, total);
        emit PrizePaidByBackend(winner);
    }

    /// @notice The winner's own exit. Opens `directClaimDelay` after the draw and
    ///         is never paused: nobody, the admin included, can close it (§4.2).
    function claimPrize() external nonReentrant {
        if (state != RoundState.COMPLETED) revert InvalidState();
        if (block.timestamp < directClaimOpensAt()) revert DirectClaimNotOpen();
        uint256 total = _settle(msg.sender);
        usdc.safeTransfer(msg.sender, total);
        emit PrizeShare(msg.sender, msg.sender, total);
        emit PrizeClaimed(msg.sender, total);
        emit PrizeClaimedDirect(msg.sender);
    }

    /// @dev The checks every payout shares, and the one place a prize is marked
    ///      paid — before any transfer.
    function _settle(address winner) private returns (uint256 total) {
        if (state != RoundState.COMPLETED) revert InvalidState();
        if (block.timestamp >= claimDeadline()) revert ClaimWindowClosed();
        if (hasClaimed[winner] || forfeited[winner]) revert AlreadyClaimed();
        total = prizeTotal(winner);
        if (total == 0) revert NotWinner();
        hasClaimed[winner] = true;
        prizesOutstanding -= total;
    }

    function directClaimOpensAt() public view returns (uint256) {
        if (state != RoundState.COMPLETED) return 0;
        return completedTime + _cfg.directClaimDelay;
    }

    /// @notice After this moment no prize of this round can be paid. The clock
    ///         stands still while the round is paused: a long pause must not burn
    ///         the prizes of people who depend on the backend (§4.3).
    function claimDeadline() public view returns (uint256) {
        if (state != RoundState.COMPLETED) return 0;
        return completedTime + _cfg.claimWindow + pausedTotal + _pauseSinceCompletion();
    }

    function _pauseSinceCompletion() private view returns (uint256) {
        if (!paused || state != RoundState.COMPLETED) return 0;
        uint256 from = pausedAt > completedTime ? pausedAt : completedTime;
        return block.timestamp - from;
    }

    /// @notice Mark an uncollected prize forfeited once the window has closed.
    ///         Open to anyone: it moves no money, it only makes the amount
    ///         withdrawable to `forfeitRecipient` (§4.4).
    function sweepExpired(address winner) external onlyState(RoundState.COMPLETED) whenNotPaused {
        if (block.timestamp < claimDeadline()) revert ClaimWindowOpen();
        if (hasClaimed[winner] || forfeited[winner]) revert AlreadyClaimed();
        uint256 total = prizeTotal(winner);
        if (total == 0) revert NotWinner();
        forfeited[winner] = true;
        prizesOutstanding -= total;
        forfeitOwed += total;
        emit PrizeForfeited(winner, total);
    }

    // ───────────────────────── fee, forfeits, remainder ─────────────────────────

    function feeRecipientCount() external view returns (uint256) {
        return _feePayout.length;
    }

    function feeRecipientAt(uint256 i) external view returns (address) {
        return _feePayout[i];
    }

    /// @notice The line's treasury: the first fee recipient.
    function treasury() external view returns (address) {
        return _feePayout[0];
    }

    /// @notice Share `i` of the fee. Share 0 takes what rounding leaves, so the
    ///         shares add up to `feeOwed` exactly.
    function feeShare(uint256 i) public view returns (uint256) {
        uint256 n = _feePayout.length;
        if (i >= n) revert InvalidAmount();
        if (i > 0) return (feeOwed * _cfg.feeSharesBps[i]) / BPS_DENOMINATOR;
        uint256 others = 0;
        for (uint256 j = 1; j < n; j++) {
            others += (feeOwed * _cfg.feeSharesBps[j]) / BPS_DENOMINATOR;
        }
        return feeOwed - others;
    }

    /// @notice Send fee share `i` to its recipient. Anyone may call; each share is
    ///         paid on its own, so a recipient that cannot receive holds nobody else.
    function withdrawFee(uint256 i) external nonReentrant onlyState(RoundState.COMPLETED) {
        if (feePaid[i]) revert AlreadyClaimed();
        uint256 amount = feeShare(i);
        feePaid[i] = true;
        feeUnpaid -= amount;
        address to = _feePayout[i];
        if (amount > 0) usdc.safeTransfer(to, amount);
        emit FeePaid(i, to, amount);
    }

    function withdrawForfeits() external nonReentrant {
        uint256 amount = forfeitOwed;
        if (amount == 0) revert NothingToWithdraw();
        forfeitOwed = 0;
        usdc.safeTransfer(forfeitRecipient, amount);
        emit ForfeitsWithdrawn(forfeitRecipient, amount);
    }

    /// @notice USDC that belongs to nobody: sent here outside ticket purchases.
    ///         In a completed round — once the window has closed and every prize
    ///         is paid or forfeited; never touches unpaid fee shares or forfeits.
    ///         In a cancelled round — at any time; never touches ticket money
    ///         still owed back to participants.
    function withdrawRemainder() external nonReentrant {
        uint256 held;
        if (state == RoundState.COMPLETED) {
            if (block.timestamp < claimDeadline()) revert ClaimWindowOpen();
            if (prizesOutstanding != 0) revert InvalidState();
            held = feeUnpaid + forfeitOwed;
        } else if (state == RoundState.CANCELLED) {
            held = refundsOutstanding;
        } else {
            revert InvalidState();
        }
        uint256 balance = usdc.balanceOf(address(this));
        if (balance <= held) revert NothingToWithdraw();
        uint256 amount = balance - held;
        address to = _feePayout[0];
        usdc.safeTransfer(to, amount);
        emit RemainderWithdrawn(to, amount);
    }

    /// @notice Fee recipient `i` moves his own payout address (a lost or
    ///         blacklisted wallet). Only he can: not the admin, not another recipient.
    function setFeePayout(uint256 i, address newAddress) external {
        if (i >= _feePayout.length || _feePayout[i] != msg.sender) revert NotAuthorized();
        if (!_canReceive(newAddress)) revert InvalidAddress();
        _feePayout[i] = newAddress;
        emit FeePayoutChanged(i, msg.sender, newAddress);
    }

    /// @notice The forfeit recipient moves his own payout address.
    function setForfeitPayout(address newAddress) external {
        if (forfeitRecipient != msg.sender) revert NotAuthorized();
        if (!_canReceive(newAddress)) revert InvalidAddress();
        forfeitRecipient = newAddress;
        emit ForfeitPayoutChanged(msg.sender, newAddress);
    }

    // ───────────────────────── refunds ─────────────────────────

    /// @notice A participant's own exit from a cancelled round. Never paused.
    function claimRefund() external nonReentrant onlyState(RoundState.CANCELLED) {
        uint256 amount = _settleRefund(msg.sender);
        usdc.safeTransfer(msg.sender, amount);
        emit RefundClaimed(msg.sender, amount);
    }

    function claimRefundFor(address participant, address recipient)
        external
        onlyRole(BACKEND_ROLE)
        nonReentrant
        onlyState(RoundState.CANCELLED)
        whenNotPaused
    {
        if (participant == address(0) || !_canReceive(recipient)) revert InvalidAddress();
        uint256 amount = _settleRefund(participant);
        usdc.safeTransfer(recipient, amount);
        emit RefundClaimed(participant, amount);
    }

    function _settleRefund(address participant) private returns (uint256 amount) {
        if (hasClaimedRefund[participant]) revert AlreadyClaimed();
        uint256 count = ticketCount[participant];
        if (count == 0) revert InvalidAmount();
        hasClaimedRefund[participant] = true;
        amount = count * _cfg.ticketPrice;
        refundsOutstanding -= amount;
    }

    // ───────────────────────── brake ─────────────────────────

    /// @notice Stops the backend's paths: buying, paying prizes, refunds on
    ///         someone's behalf, and forfeiture. A person's own exits stay open.
    function pause() external {
        if (!hasRole(OPERATOR_ROLE, msg.sender) && !hasRole(DEFAULT_ADMIN_ROLE, msg.sender)) revert NotAuthorized();
        if (paused) revert InvalidState();
        paused = true;
        pausedAt = block.timestamp;
        emit Paused(msg.sender);
    }

    /// @notice Only the admin lifts the pause: a stolen operator key must not be
    ///         able to undo the admin's brake.
    function unpause() external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (!paused) revert InvalidState();
        pausedTotal += _pauseSinceCompletion();
        paused = false;
        emit Unpaused(msg.sender);
    }

    /// @dev A round without an admin could never be unpaused: Telegram winners'
    ///      prizes and the forfeits would be stuck for good.
    function renounceRole(bytes32 role, address callerConfirmation) public override {
        if (role == DEFAULT_ADMIN_ROLE) revert NotAuthorized();
        super.renounceRole(role, callerConfirmation);
    }

    // ───────────────────────── views ─────────────────────────

    /// @notice Which blueprint this round was built from. V2 rounds have no such function.
    function blueprintVersion() external pure returns (uint256) {
        return 1;
    }

    function config() external view returns (RoundConfigV1 memory) {
        return _cfg;
    }

    function TICKET_PRICE() external view returns (uint256) {
        return _cfg.ticketPrice;
    }

    function minParticipants() external view returns (uint256) {
        return _cfg.minParticipants;
    }

    function getParticipantCount() external view returns (uint256) {
        return participants.length;
    }

    function getWinners() external view returns (address[3] memory, uint256[3] memory) {
        return (winners, prizes);
    }

    function getTimeRemaining() external view returns (uint256) {
        if (block.timestamp >= roundEndTime) return 0;
        return roundEndTime - block.timestamp;
    }

    function getBalance() external view returns (uint256) {
        return usdc.balanceOf(address(this));
    }

    function isWinner(address addr) external view returns (bool) {
        for (uint256 i = 0; i < 3; i++) {
            if (winners[i] == addr) return state == RoundState.COMPLETED;
        }
        return false;
    }

    /// @notice What `addr` can still be paid: zero once paid or forfeited (as in V2).
    function getPrizeAmount(address addr) external view returns (uint256) {
        if (hasClaimed[addr] || forfeited[addr]) return 0;
        return prizeTotal(addr);
    }

    function _canReceive(address a) private view returns (bool) {
        return a != address(0) && a != address(this) && !RoundConfigLib.isPseudo(a);
    }
}
