// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/access/AccessControl.sol";
import "@openzeppelin/contracts/utils/Pausable.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@chainlink/contracts/src/v0.8/automation/interfaces/AutomationCompatibleInterface.sol";
import {IRoundDeployer, IFactoryRound} from "./IRoundDeployer.sol";

/// @title LotteryFactoryV3 — the last factory
/// @notice Design: docs/V3_FACTORY_DESIGN.md §2. This contract is deployed once
///         and keeps its address. What changes over time lives elsewhere:
///   - round logic lives in blueprints (deployers) registered here by version;
///   - a line's settings are opaque bytes that only its blueprint understands.
///         A round, once created, never changes.
/// @dev There is no factory-wide operator. A line is acted on by its own
///      operator or by the admin: a stolen operator key of one line can do
///      nothing to another.
contract LotteryFactoryV3 is AccessControl, Pausable, ReentrancyGuard, AutomationCompatibleInterface {
    /// @dev A new blueprint becomes usable this long after it is proposed, so a
    ///      stolen admin key cannot slip one in unnoticed.
    uint256 public constant DEPLOYER_DELAY = 48 hours;
    uint256 public constant MIN_PARTNER_CONFIG_DELAY = 48 hours;
    uint256 public constant MAX_CONFIG_DELAY = 7 days;

    bytes32 private constant ROUND_ADMIN = 0x00;
    bytes32 private constant ROUND_OPERATOR = keccak256("OPERATOR_ROLE");
    bytes32 private constant ROUND_BACKEND = keccak256("BACKEND_ROLE");

    // RoundState values, fixed for every blueprint: OPEN, DRAWING, COMPLETED, CANCELLED.
    uint8 private constant STATE_OPEN = 0;
    uint8 private constant STATE_COMPLETED = 2;

    struct Line {
        bytes32 label;
        address admin;            // DEFAULT_ADMIN_ROLE on this line's rounds
        address lineOperator;     // may create, draw and cancel rounds of this line
        uint16 blueprintVersion;
        uint32 configDelay;       // how long a proposed change waits; can only be raised
        bool active;              // false: no new rounds; the live round plays out
        bool automationEnabled;
        bool autoCreate;
        address currentRound;
        bytes cfgData;            // settings of the next round, for the blueprint
    }

    struct PendingUpdate {
        bool exists;
        address admin;
        address lineOperator;
        uint16 blueprintVersion;
        uint64 readyAt;
        bytes cfgData;
    }

    mapping(uint16 => address) public deployerOf;
    mapping(uint16 => address) public proposedDeployer;
    mapping(uint16 => uint256) public deployerProposedAt;
    mapping(uint16 => bool) public deployerDisabled;
    uint256 public deployerCount;
    uint256 public adminCount;

    Line[] private _lines;
    mapping(uint256 => PendingUpdate) private _pending;
    mapping(uint256 => address[]) private _lineRounds;

    address[] public allRounds;
    mapping(address => bool) public isValidRound;
    mapping(address => uint256) public lineOf;
    mapping(address => uint16) public versionOf;

    event DeployerProposed(uint16 indexed version, address deployer, uint256 readyAt);
    event DeployerActivated(uint16 indexed version, address deployer);
    event DeployerProposalCancelled(uint16 indexed version);
    event DeployerDisabled(uint16 indexed version);
    event LineConfigDelayRaised(uint256 indexed lineId, uint32 configDelay);
    event LineCreated(uint256 indexed lineId, bytes32 label, address admin, address lineOperator, uint16 version, uint32 configDelay);
    event LineUpdateProposed(uint256 indexed lineId, address admin, address lineOperator, uint16 version, bytes32 cfgHash, uint256 readyAt);
    event LineUpdateApplied(uint256 indexed lineId, address admin, address lineOperator, uint16 version, bytes32 cfgHash);
    event LineUpdateCancelled(uint256 indexed lineId);
    event LineActiveSet(uint256 indexed lineId, bool active);
    event LineAutomationSet(uint256 indexed lineId, bool automationEnabled, bool autoCreate);
    event RoundCreated(uint256 indexed lineId, address indexed round, uint256 roundNumber, uint16 version);
    event AutomationTriggered(uint256 indexed lineId, address indexed round, string action);

    error InvalidAddress();
    error UnknownLine();
    error UnknownBlueprint();
    error VersionTaken();
    error NothingProposed();
    error TooEarly();
    error NotAuthorized();
    error LineInactive();
    error RoundStillActive();
    error NoActiveRound();
    error BadRound(uint8 code);
    error BadDelay();
    error NothingToDo();
    error LastAdmin();

    constructor(address admin) {
        if (admin == address(0)) revert InvalidAddress();
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
    }

    // ───────────────────────── blueprints ─────────────────────────

    /// @notice Propose a blueprint under a new version number. Existing versions
    ///         never change.
    function proposeDeployer(uint16 version, address deployer) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (version == 0 || deployerOf[version] != address(0)) revert VersionTaken();
        if (deployer == address(0) || deployer.code.length == 0) revert InvalidAddress();
        proposedDeployer[version] = deployer;
        deployerProposedAt[version] = block.timestamp;
        emit DeployerProposed(version, deployer, block.timestamp + DEPLOYER_DELAY);
    }

    /// @notice Make a proposed blueprint usable. Only the very first one, while
    ///         the factory has none and so nothing to protect, needs no wait;
    ///         every other waits DEPLOYER_DELAY from its proposal.
    function activateDeployer(uint16 version) external onlyRole(DEFAULT_ADMIN_ROLE) {
        address deployer = proposedDeployer[version];
        if (deployer == address(0)) revert NothingProposed();
        if (deployerCount != 0 && block.timestamp < deployerProposedAt[version] + DEPLOYER_DELAY) revert TooEarly();
        deployerOf[version] = deployer;
        deployerCount++;
        delete proposedDeployer[version];
        delete deployerProposedAt[version];
        emit DeployerActivated(version, deployer);
    }

    function cancelDeployerProposal(uint16 version) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (proposedDeployer[version] == address(0)) revert NothingProposed();
        delete proposedDeployer[version];
        delete deployerProposedAt[version];
        emit DeployerProposalCancelled(version);
    }

    /// @notice Take an activated blueprint out of use, at once and for good: no
    ///         line can create another round from it or be moved to it. Rounds
    ///         already created are not affected. The brake for a blueprint found
    ///         to be faulty; a line on it is moved to another version by
    ///         `proposeLineUpdate`.
    function disableDeployer(uint16 version) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (deployerOf[version] == address(0)) revert UnknownBlueprint();
        deployerDisabled[version] = true;
        emit DeployerDisabled(version);
    }

    /// @dev A factory without an admin could never get a new blueprint or a
    ///      changed line: the last admin cannot be removed, by anyone.
    function _grantRole(bytes32 role, address account) internal override returns (bool granted) {
        granted = super._grantRole(role, account);
        if (granted && role == DEFAULT_ADMIN_ROLE) adminCount++;
    }

    function _revokeRole(bytes32 role, address account) internal override returns (bool revoked) {
        if (role == DEFAULT_ADMIN_ROLE && adminCount == 1 && hasRole(role, account)) revert LastAdmin();
        revoked = super._revokeRole(role, account);
        if (revoked && role == DEFAULT_ADMIN_ROLE) adminCount--;
    }

    // ───────────────────────── lines ─────────────────────────

    /// @param configDelay 0 for our own lines; a partner's line gets a wait of at
    ///        least 48 hours, so that his share cannot be redirected overnight.
    ///        It can later be raised (`raiseLineConfigDelay`), never lowered.
    function createLine(
        bytes32 label,
        address admin,
        address lineOperator,
        uint16 version,
        bytes calldata cfgData,
        uint32 configDelay
    ) external onlyRole(DEFAULT_ADMIN_ROLE) returns (uint256 lineId) {
        if (configDelay != 0 && (configDelay < MIN_PARTNER_CONFIG_DELAY || configDelay > MAX_CONFIG_DELAY)) {
            revert BadDelay();
        }
        _checkLineSettings(admin, lineOperator, version, cfgData);

        lineId = _lines.length;
        Line storage line = _lines.push();
        line.label = label;
        line.admin = admin;
        line.lineOperator = lineOperator;
        line.blueprintVersion = version;
        line.configDelay = configDelay;
        line.active = true;
        line.cfgData = cfgData;

        emit LineCreated(lineId, label, admin, lineOperator, version, configDelay);
        emit LineUpdateApplied(lineId, admin, lineOperator, version, keccak256(cfgData));
    }

    /// @notice Change a line's admin, operator, blueprint or settings. Takes
    ///         effect from the next round, after the line's `configDelay`; with no
    ///         delay it applies at once. A round already created is never touched.
    function proposeLineUpdate(
        uint256 lineId,
        address admin,
        address lineOperator,
        uint16 version,
        bytes calldata cfgData
    ) external onlyRole(DEFAULT_ADMIN_ROLE) {
        Line storage line = _line(lineId);
        _checkLineSettings(admin, lineOperator, version, cfgData);

        uint64 readyAt = uint64(block.timestamp + line.configDelay);
        PendingUpdate storage p = _pending[lineId];
        p.exists = true;
        p.admin = admin;
        p.lineOperator = lineOperator;
        p.blueprintVersion = version;
        p.readyAt = readyAt;
        p.cfgData = cfgData;
        emit LineUpdateProposed(lineId, admin, lineOperator, version, keccak256(cfgData), readyAt);

        if (line.configDelay == 0) _applyLineUpdate(lineId);
    }

    function applyLineUpdate(uint256 lineId) external onlyRole(DEFAULT_ADMIN_ROLE) {
        _line(lineId);
        PendingUpdate storage p = _pending[lineId];
        if (!p.exists) revert NothingProposed();
        if (block.timestamp < p.readyAt) revert TooEarly();
        // The blueprint may have been taken out of use while the change waited.
        if (deployerDisabled[p.blueprintVersion]) revert UnknownBlueprint();
        _applyLineUpdate(lineId);
    }

    function cancelLineUpdate(uint256 lineId) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (!_pending[lineId].exists) revert NothingProposed();
        delete _pending[lineId];
        emit LineUpdateCancelled(lineId);
    }

    function _applyLineUpdate(uint256 lineId) private {
        PendingUpdate storage p = _pending[lineId];
        Line storage line = _lines[lineId];
        line.admin = p.admin;
        line.lineOperator = p.lineOperator;
        line.blueprintVersion = p.blueprintVersion;
        line.cfgData = p.cfgData;
        emit LineUpdateApplied(lineId, p.admin, p.lineOperator, p.blueprintVersion, keccak256(p.cfgData));
        delete _pending[lineId];
    }

    function _checkLineSettings(address admin, address lineOperator, uint16 version, bytes calldata cfgData)
        private
        view
    {
        if (admin == address(0) || lineOperator == address(0)) revert InvalidAddress();
        address deployer = deployerOf[version];
        if (deployer == address(0) || deployerDisabled[version]) revert UnknownBlueprint();
        IRoundDeployer(deployer).validate(cfgData);
    }

    /// @notice Lengthen the wait before a line's changes apply. It can only grow:
    ///         a longer wait protects the partner more, a shorter one would let
    ///         the protection be removed on the quiet.
    function raiseLineConfigDelay(uint256 lineId, uint32 configDelay) external onlyRole(DEFAULT_ADMIN_ROLE) {
        Line storage line = _line(lineId);
        if (configDelay <= line.configDelay || configDelay < MIN_PARTNER_CONFIG_DELAY || configDelay > MAX_CONFIG_DELAY)
        {
            revert BadDelay();
        }
        line.configDelay = configDelay;
        emit LineConfigDelayRaised(lineId, configDelay);
    }

    /// @notice Stop or resume a line. Stopping blocks new rounds only: the live
    ///         round can still be drawn, cancelled and paid.
    function setLineActive(uint256 lineId, bool active) external onlyRole(DEFAULT_ADMIN_ROLE) {
        _line(lineId).active = active;
        emit LineActiveSet(lineId, active);
    }

    function setLineAutomation(uint256 lineId, bool automationEnabled, bool autoCreate)
        external
        onlyRole(DEFAULT_ADMIN_ROLE)
    {
        Line storage line = _line(lineId);
        line.automationEnabled = automationEnabled;
        line.autoCreate = autoCreate;
        emit LineAutomationSet(lineId, automationEnabled, autoCreate);
    }

    // ───────────────────────── rounds ─────────────────────────

    /// @notice A new round of line 0: the same call the V2 runbook used.
    function createRound() external whenNotPaused nonReentrant returns (address) {
        _authLine(0);
        return _createRound(0);
    }

    function createRound(uint256 lineId) external whenNotPaused nonReentrant returns (address) {
        _authLine(lineId);
        return _createRound(lineId);
    }

    /// @dev Works while the factory is paused and while the line is inactive: a
    ///      round that took people's money must always be drawable or cancellable.
    function initiateDraw(uint256 lineId) external {
        _authLine(lineId);
        IFactoryRound(_current(lineId)).initiateDraw();
    }

    function cancelRound(uint256 lineId, string calldata reason) external {
        _authLine(lineId);
        IFactoryRound(_current(lineId)).cancelRound(reason);
    }

    /// @notice Cancel a round whose draw got no answer from VRF in time, so that
    ///         the line can go on and the participants can take their money back.
    function cancelDueToVRFTimeout(uint256 lineId) external {
        _authLine(lineId);
        IFactoryRound(_current(lineId)).cancelDueToVRFTimeout();
    }

    function _authLine(uint256 lineId) private view {
        Line storage line = _line(lineId);
        if (msg.sender != line.lineOperator && !hasRole(DEFAULT_ADMIN_ROLE, msg.sender)) revert NotAuthorized();
    }

    function _createRound(uint256 lineId) private returns (address round) {
        Line storage line = _lines[lineId];
        if (!line.active) revert LineInactive();
        if (line.currentRound != address(0) && IFactoryRound(line.currentRound).state() < STATE_COMPLETED) {
            revert RoundStillActive();
        }

        uint16 version = line.blueprintVersion;
        if (deployerDisabled[version]) revert UnknownBlueprint();
        address deployer = deployerOf[version];
        // While `deploy` runs, the registry still shows the line's previous round
        // as current: a blueprint may read it (to carry something over) but the
        // new round is registered only after it has been checked.
        round = IRoundDeployer(deployer).deploy(lineId, line.admin, line.cfgData);
        _verifyRound(round, lineId, line, deployer);

        allRounds.push(round);
        _lineRounds[lineId].push(round);
        isValidRound[round] = true;
        lineOf[round] = lineId;
        versionOf[round] = version;
        line.currentRound = round;

        emit RoundCreated(lineId, round, _lineRounds[lineId].length, version);
    }

    /// @dev Everything else in the system treats a registered round as genuine,
    ///      so what a blueprint returns is checked before it gets in (§2.4).
    function _verifyRound(address round, uint256 lineId, Line storage line, address deployer) private view {
        if (round.code.length == 0 || isValidRound[round]) revert BadRound(1);
        IFactoryRound r = IFactoryRound(round);
        if (r.factory() != address(this)) revert BadRound(2);
        if (r.lineId() != lineId) revert BadRound(3);
        if (r.configHash() != keccak256(line.cfgData)) revert BadRound(4);
        if (!r.hasRole(ROUND_ADMIN, line.admin)) revert BadRound(5);
        if (!r.hasRole(ROUND_OPERATOR, address(this))) revert BadRound(6);
        if (
            r.hasRole(ROUND_ADMIN, deployer) || r.hasRole(ROUND_OPERATOR, deployer)
                || r.hasRole(ROUND_BACKEND, deployer)
        ) revert BadRound(7);
        if (r.state() != STATE_OPEN) revert BadRound(8);
    }

    // ───────────────────────── automation ─────────────────────────

    /// @param checkData abi.encode(lineId): one upkeep per line, no loop over lines.
    function checkUpkeep(bytes calldata checkData)
        external
        view
        override
        returns (bool upkeepNeeded, bytes memory performData)
    {
        if (checkData.length != 32) return (false, "");
        uint256 lineId = abi.decode(checkData, (uint256));
        uint8 action = _dueAction(lineId);
        if (action == 0) return (false, "");
        return (true, abi.encode(lineId, action));
    }

    /// @dev Anyone can call this with any data, so nothing in `performData` is
    ///      trusted: the action is recomputed from the line's own state.
    function performUpkeep(bytes calldata performData) external override nonReentrant {
        (uint256 lineId, uint8 wanted) = abi.decode(performData, (uint256, uint8));
        uint8 action = _dueAction(lineId);
        if (action == 0 || action != wanted) revert NothingToDo();

        if (action == 1) {
            address round = _lines[lineId].currentRound;
            IFactoryRound(round).automationPerform();
            emit AutomationTriggered(lineId, round, "roundAction");
        } else {
            address created = _createRound(lineId);
            emit AutomationTriggered(lineId, created, "createRound");
        }
    }

    /// @return 0 nothing; 1 the current round has something due — it knows what
    ///         (in blueprint 1: draw, or cancel a round that ended below the
    ///         minimum, or cancel a draw VRF never answered); 2 create the next round.
    function _dueAction(uint256 lineId) private view returns (uint8) {
        if (lineId >= _lines.length) return 0;
        Line storage line = _lines[lineId];
        if (!line.automationEnabled || line.currentRound == address(0)) return 0;

        IFactoryRound r = IFactoryRound(line.currentRound);
        if (r.state() < STATE_COMPLETED) return r.automationDue() ? 1 : 0;
        if (line.autoCreate && line.active && !paused() && !deployerDisabled[line.blueprintVersion]) return 2;
        return 0;
    }

    // ───────────────────────── brake ─────────────────────────

    /// @notice Stops the creation of rounds on every line. Live rounds are not
    ///         affected: each has its own pause.
    function pause() external onlyRole(DEFAULT_ADMIN_ROLE) {
        _pause();
    }

    function unpause() external onlyRole(DEFAULT_ADMIN_ROLE) {
        _unpause();
    }

    // ───────────────────────── views ─────────────────────────

    function _line(uint256 lineId) private view returns (Line storage) {
        if (lineId >= _lines.length) revert UnknownLine();
        return _lines[lineId];
    }

    function _current(uint256 lineId) private view returns (address round) {
        round = _line(lineId).currentRound;
        if (round == address(0)) revert NoActiveRound();
    }

    function lineCount() external view returns (uint256) {
        return _lines.length;
    }

    function getLine(uint256 lineId) external view returns (Line memory) {
        return _line(lineId);
    }

    function getPendingUpdate(uint256 lineId) external view returns (PendingUpdate memory) {
        return _pending[lineId];
    }

    function currentRoundOf(uint256 lineId) external view returns (address) {
        return _line(lineId).currentRound;
    }

    function roundCountOf(uint256 lineId) external view returns (uint256) {
        return _lineRounds[lineId].length;
    }

    function roundsOfLine(uint256 lineId, uint256 index) external view returns (address) {
        return _lineRounds[lineId][index];
    }

    function getRoundCount() external view returns (uint256) {
        return allRounds.length;
    }

    function getRoundInfoOf(uint256 lineId)
        public
        view
        returns (address roundAddress, uint256 participantCount, uint256 timeRemaining, uint8 state)
    {
        roundAddress = _current(lineId);
        IFactoryRound r = IFactoryRound(roundAddress);
        return (roundAddress, r.getParticipantCount(), r.getTimeRemaining(), r.state());
    }

    /// @notice Line 0, under the names the V2 factory used: existing code that
    ///         knows one lottery keeps working.
    function currentRound() external view returns (address) {
        if (_lines.length == 0) return address(0);
        return _lines[0].currentRound;
    }

    function getCurrentRoundInfo()
        external
        view
        returns (address roundAddress, uint256 participantCount, uint256 timeRemaining, uint8 state)
    {
        return getRoundInfoOf(0);
    }
}
