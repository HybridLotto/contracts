// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @notice Settings of one round, blueprint 1. The factory stores them as opaque
///         bytes (`abi.encode(RoundConfigV1)`) and never looks inside: only the
///         blueprint knows the layout and the bounds (docs/V3_FACTORY_DESIGN.md §2.1, §3).
struct RoundConfigV1 {
    address usdc;
    address operator;            // OPERATOR_ROLE on the round
    address backend;             // BACKEND_ROLE on the round
    address[] feeRecipients;     // 1..4; [0] is the line's treasury
    uint16[] feeSharesBps;       // shares of the platform fee, sum 10000
    address forfeitRecipient;    // receives prizes nobody collected in time
    uint256 ticketPrice;
    uint16 platformFeeBps;       // share of the pool
    uint16[3] prizeSharesBps;    // shares of the prize pool, sum 10000
    uint32 minParticipants;      // tickets, not people
    uint32 maxParticipants;
    uint32 roundDuration;
    uint32 directClaimDelay;     // a winner may claim by himself only after this
    uint32 claimWindow;          // after this the prize is forfeited
    address vrfCoordinator;
    uint256 subscriptionId;
    bytes32 keyHash;
    uint32 callbackGasLimit;
}

library RoundConfigLib {
    uint256 internal constant BPS = 10000;
    uint256 internal constant MAX_FEE_RECIPIENTS = 4;

    error BadConfig(uint8 code);

    /// @dev A Stars buyer is on chain as 0x + 26 zero hex digits + chat id: an
    ///      address nobody holds a key for. USDC sent there is gone.
    function isPseudo(address a) internal pure returns (bool) {
        return uint160(a) >> 56 == 0;
    }

    /// @dev Reverts with a numbered reason. Called by the deployer's `validate`
    ///      (when a line's settings are proposed) and by the round's constructor.
    function validate(RoundConfigV1 memory c) internal pure {
        if (c.usdc == address(0) || c.operator == address(0) || c.backend == address(0)) revert BadConfig(1);
        if (c.vrfCoordinator == address(0) || c.subscriptionId == 0 || c.keyHash == bytes32(0)) revert BadConfig(2);
        if (c.ticketPrice == 0) revert BadConfig(3);
        if (c.platformFeeBps > 3000) revert BadConfig(4);

        uint256 sum = 0;
        for (uint256 i = 0; i < 3; i++) {
            if (c.prizeSharesBps[i] == 0) revert BadConfig(5);
            sum += c.prizeSharesBps[i];
        }
        if (sum != BPS) revert BadConfig(5);

        // Fewer than three tickets and three distinct winning tickets do not exist.
        if (c.minParticipants < 3 || c.minParticipants > c.maxParticipants) revert BadConfig(6);
        if (c.maxParticipants > 10000) revert BadConfig(7);
        if (c.roundDuration < 1 hours || c.roundDuration > 7 days) revert BadConfig(8);
        if (c.directClaimDelay < 1 hours || c.directClaimDelay > 72 hours) revert BadConfig(9);
        if (c.claimWindow < 7 days || c.claimWindow > 30 days) revert BadConfig(10);
        if (c.callbackGasLimit < 350_000 || c.callbackGasLimit > 2_500_000) revert BadConfig(11);

        uint256 n = c.feeRecipients.length;
        if (n == 0 || n > MAX_FEE_RECIPIENTS || n != c.feeSharesBps.length) revert BadConfig(12);
        sum = 0;
        for (uint256 i = 0; i < n; i++) {
            address r = c.feeRecipients[i];
            if (r == address(0) || isPseudo(r)) revert BadConfig(13);
            if (c.feeSharesBps[i] == 0) revert BadConfig(14);
            sum += c.feeSharesBps[i];
            for (uint256 j = 0; j < i; j++) {
                if (c.feeRecipients[j] == r) revert BadConfig(15);
            }
        }
        if (sum != BPS) revert BadConfig(14);
        if (c.forfeitRecipient == address(0) || isPseudo(c.forfeitRecipient)) revert BadConfig(16);
    }
}
