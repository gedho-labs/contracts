// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {LighterCodec} from "../../src/codec/LighterCodec.sol";
import {GedhoControl} from "../../src/control/GedhoControl.sol";
import {IGedhoQueue} from "../../src/interfaces/IGedhoQueue.sol";
import {IGedhoSeries} from "../../src/interfaces/IGedhoSeries.sol";
import {IGedhoVault} from "../../src/interfaces/IGedhoVault.sol";
import {IReportOracle} from "../../src/interfaces/IReportOracle.sol";
import {IZkLighter} from "../../src/interfaces/IZkLighter.sol";
import {ReportOracle} from "../../src/oracle/ReportOracle.sol";
import {QueueAddresses} from "../../src/types/QueueState.sol";
import {VaultAddresses} from "../../src/types/VaultState.sol";
import {QueueHarness} from "../queue/QueueHarness.sol";
import {SeriesHarness} from "../series/SeriesHarness.sol";
import {ExtensionSize} from "./ExtensionSize.sol";
import {VaultSetup} from "./VaultSetup.sol";
import {VaultSize} from "./VaultSize.sol";
import {WindDownSize} from "./WindDownSize.sol";

/// @notice The code of every contract that is deployed stays below 45 KB (46,080 bytes). Robinhood Chain
/// allows 96 KB. Above 40 KB (40,960 bytes) the test still passes but warns: the pull request must then
/// say how the contract shrinks.
contract VaultCodeSizeTest is VaultSetup {
    uint256 internal constant MAX_SIZE = 46_080;
    uint256 internal constant WARNING_SIZE = 40_960;

    function test_everyContractBelowTheLimit() public {
        VaultAddresses memory a = _addresses();
        // The vault checks its other code only when it starts, so any address will do here.
        ExtensionSize extension = new ExtensionSize(a, address(1));
        WindDownSize windDown = new WindDownSize(a, address(1));
        _check("GedhoVault", address(new VaultSize(a, address(extension), address(windDown))));
        _check("VaultExtension", address(extension));
        _check("VaultWindDown", address(windDown));
        _check("GedhoControl", address(new GedhoControl()));
        _check("GedhoQueue", address(_queue()));
        _check("GedhoSeries", address(_series()));
        _check("ReportOracle", address(new ReportOracle(IGedhoVault(address(vault)), control)));
        _check("LighterCodec", address(new LighterCodec(market, address(lighter), control)));
    }

    /// @dev The queue, with one view for tests.
    function _queue() private returns (QueueHarness) {
        return new QueueHarness(
            QueueAddresses(
                market,
                control,
                vault,
                IGedhoSeries(stranger),
                IReportOracle(stranger),
                IZkLighter(address(lighter)),
                address(router),
                router.factory()
            )
        );
    }

    /// @dev The series, with functions for tests.
    function _series() private returns (SeriesHarness) {
        return new SeriesHarness(
            control,
            vault,
            IGedhoQueue(stranger),
            IReportOracle(stranger),
            IZkLighter(address(lighter)),
            usdg,
            30 days
        );
    }

    function test_limitAndWarning() public pure {
        (bool tooLarge, bool warning) = _verdict(WARNING_SIZE);
        assertFalse(tooLarge || warning);
        (tooLarge, warning) = _verdict(WARNING_SIZE + 1);
        assertFalse(tooLarge);
        assertTrue(warning);
        (tooLarge, warning) = _verdict(MAX_SIZE);
        assertFalse(tooLarge);
        (tooLarge,) = _verdict(MAX_SIZE + 1);
        assertTrue(tooLarge);
    }

    function _check(string memory name, address deployed) internal {
        uint256 size = deployed.code.length;
        emit log_named_uint(name, size);
        (bool tooLarge, bool warning) = _verdict(size);
        if (warning) {
            emit log(string.concat(
                    "WARNING: ", name, " is above 40 KB. Say in the PR how it shrinks."
                ));
        }
        assertFalse(tooLarge, string.concat(name, " is above 45 KB"));
    }

    function _verdict(uint256 size) internal pure returns (bool tooLarge, bool warning) {
        return (size > MAX_SIZE, size > WARNING_SIZE);
    }
}
