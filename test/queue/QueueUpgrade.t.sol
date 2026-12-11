// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {UUPSUpgradeable} from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";

import {
    IGedhoAccess,
    IGedhoControl,
    IGedhoUpgradeable
} from "../../src/interfaces/IGedhoControl.sol";
import {IGedhoSeries} from "../../src/interfaces/IGedhoSeries.sol";
import {IReportOracle} from "../../src/interfaces/IReportOracle.sol";
import {IZkLighter} from "../../src/interfaces/IZkLighter.sol";
import {QueueAddresses} from "../../src/types/QueueState.sol";
import {QueueHarness} from "./QueueHarness.sol";
import {QueueSetup} from "./QueueSetup.sol";

/// @notice The next version of the queue, with nothing else changed.
contract QueueHarnessV2 is QueueHarness {
    constructor(QueueAddresses memory a) QueueHarness(a) {}

    function version() public pure override returns (uint256) {
        return 2;
    }
}

/// @notice The queue behind its proxy.
contract QueueUpgradeTest is QueueSetup {
    function _next(IGedhoControl control_) internal returns (address) {
        return address(
            new QueueHarnessV2(
                QueueAddresses(
                    market,
                    control_,
                    vault,
                    IGedhoSeries(address(seriesInfo)),
                    IReportOracle(address(oracle)),
                    IZkLighter(address(lighter)),
                    address(router),
                    router.factory()
                )
            )
        );
    }

    function test_upgradeThrough72HoursKeepsTheRequests() public {
        uint256 requestId = _request(alice, 100e6, 0);
        bytes memory request = abi.encode(q.entryRequest(requestId));
        bytes memory data = abi.encodeCall(UUPSUpgradeable.upgradeToAndCall, (_next(control), ""));
        _throughTimelock(timelock72, address(q), data);
        assertEq(q.version(), 2);
        assertEq(abi.encode(q.entryRequest(requestId)), request);
    }

    function test_onlyThe72HourTimelockUpgrades() public {
        address next = _next(control);
        vm.prank(admin);
        vm.expectRevert(IGedhoAccess.NotTimelock.selector);
        UUPSUpgradeable(address(q)).upgradeToAndCall(next, "");
    }

    function test_otherValuesAreRefused() public {
        address other = _next(IGedhoControl(stranger));
        vm.prank(address(timelock72));
        vm.expectRevert(abi.encodeWithSelector(IGedhoUpgradeable.WrongFingerprint.selector, other));
        UUPSUpgradeable(address(q)).upgradeToAndCall(other, "");
    }
}
