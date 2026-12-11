// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

/// @notice The part of the Chainlink price feed interface that Gedho reads.
interface IAggregatorV3 {
    function decimals() external view returns (uint8);

    function description() external view returns (string memory);

    /// @notice Phase of the feed, the upper bits of a round id. Rounds start again in every phase.
    function phaseId() external view returns (uint16);

    function latestRoundData()
        external
        view
        returns (
            uint80 roundId,
            int256 answer,
            uint256 startedAt,
            uint256 updatedAt,
            uint80 answeredInRound
        );

    /// @notice An earlier round. Used to check a fill against the price of its time.
    function getRoundData(uint80 roundId)
        external
        view
        returns (
            uint80 id,
            int256 answer,
            uint256 startedAt,
            uint256 updatedAt,
            uint80 answeredInRound
        );
}
