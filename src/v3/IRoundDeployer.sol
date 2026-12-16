// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @notice A round blueprint. The factory keeps a registry of these and never
///         looks inside a line's settings: it hands the bytes to the blueprint.
interface IRoundDeployer {
    /// @notice Reverts unless `cfgData` is a valid, canonically encoded
    ///         configuration for this blueprint.
    function validate(bytes calldata cfgData) external view;

    /// @notice Deploy one round. Callable by the factory only.
    function deploy(uint256 lineId, address admin, bytes calldata cfgData) external returns (address round);
}

/// @notice What the factory needs from a round, whatever its blueprint. This is
///         the part that can never change, so it is kept to the minimum.
/// @dev Required of every round: `factory`, `lineId`, `configHash`, `hasRole`
///      (the admin and the factory's OPERATOR_ROLE must be reported truthfully),
///      and `state` with this fixed meaning: 0 open, 1 drawing, 2 completed,
///      3 cancelled; a round is born in state 0, and a line can start its next
///      round only once the current one is in state 2 or 3.
///      The rest is used only by the factory's convenience calls and may be a
///      stub in a blueprint that has no use for it.
interface IFactoryRound {
    function factory() external view returns (address);
    function lineId() external view returns (uint256);
    function configHash() external view returns (bytes32);
    function hasRole(bytes32 role, address account) external view returns (bool);
    function state() external view returns (uint8);

    // Automation. The round itself decides whether something is due and what:
    // the factory knows nothing of how a round of any blueprint lives.
    function automationDue() external view returns (bool);
    function automationPerform() external;

    // The line operator's calls through the factory.
    function initiateDraw() external;
    function cancelRound(string calldata reason) external;
    function cancelDueToVRFTimeout() external;

    // Only for the factory's `getRoundInfoOf` view.
    function getParticipantCount() external view returns (uint256);
    function getTimeRemaining() external view returns (uint256);
}
