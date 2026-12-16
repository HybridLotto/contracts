// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IRoundDeployer} from "./IRoundDeployer.sol";
import {RoundConfigV1, RoundConfigLib} from "./RoundConfigV1.sol";
import {LotteryRoundV3} from "./LotteryRoundV3.sol";

/// @notice The bounds of blueprint 1's settings, callable without deploying a
///         round. A contract of its own only to keep the deployer under the code
///         size limit; the round's constructor applies the same library itself.
contract RoundConfigValidatorV1 {
    function validate(bytes calldata cfgData) external pure {
        RoundConfigLib.validate(abi.decode(cfgData, (RoundConfigV1)));
    }
}

/// @title RoundDeployerV1 — blueprint 1
/// @notice Builds LotteryRoundV3 rounds for the factory. It has no function
///         besides these two and must stay that way: this contract is the
///         Chainlink owner of every round it builds, and an owner able to call
///         `setCoordinator` could choose the winners
///         (docs/V3_FACTORY_DESIGN.md §2.3).
contract RoundDeployerV1 is IRoundDeployer {
    address public immutable factory;
    RoundConfigValidatorV1 public immutable validator;

    error OnlyFactory();

    constructor(address factory_) {
        require(factory_ != address(0), "factory");
        factory = factory_;
        validator = new RoundConfigValidatorV1();
    }

    /// @inheritdoc IRoundDeployer
    function validate(bytes calldata cfgData) external view {
        validator.validate(cfgData);
    }

    /// @inheritdoc IRoundDeployer
    /// @dev The round checks the settings itself and hashes the very bytes it is given.
    function deploy(uint256 lineId, address admin, bytes calldata cfgData) external returns (address) {
        if (msg.sender != factory) revert OnlyFactory();
        return address(new LotteryRoundV3(msg.sender, lineId, admin, cfgData));
    }
}
