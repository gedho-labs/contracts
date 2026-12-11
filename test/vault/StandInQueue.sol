// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

/// @notice Stands for the queue, as far as the vault calls it.
contract StandInQueue {
    struct Funding {
        uint64 hour;
        uint256 exitUsdg;
        uint256 refundUsdg;
    }

    Funding[] internal _fundings;

    function fundRound(uint64 hour, uint256 exitUsdg, uint256 refundUsdg) external {
        _fundings.push(Funding(hour, exitUsdg, refundUsdg));
    }

    function fundings() external view returns (Funding[] memory) {
        return _fundings;
    }
}
