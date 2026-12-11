// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {IReportOracle} from "../../src/interfaces/IReportOracle.sol";
import {ReportOracle} from "../../src/oracle/ReportOracle.sol";
import {HoldReason, Report, ReportKind, Status} from "../../src/types/GedhoTypes.sol";
import {VaultAddresses} from "../../src/types/VaultState.sol";
import {VaultEntrySetup} from "../vault/VaultEntrySetup.sol";
import {IVaultHarness} from "../vault/VaultHarness.sol";

/// @notice The vault at 2x with its oracle, an operator and a second reporter. Seeded on the hour.
abstract contract OracleSetup is VaultEntrySetup {
    address internal operator = makeAddr("gedho.operator");
    address internal reporter = makeAddr("gedho.reporter");
    ReportOracle internal oracle;

    function setUp() public virtual override {
        super.setUp();
        vault.forceOperator(operator, true);
        vault.setLatenessCounts(true);
    }

    /// @dev The oracle is created right after the vault.
    function _addresses() internal virtual override returns (VaultAddresses memory a) {
        a = super._addresses();
        a.oracle = _nextAfterVault();
    }

    function _newVault(VaultAddresses memory a)
        internal
        virtual
        override
        returns (IVaultHarness v)
    {
        v = super._newVault(a);
        address implementation = address(new ReportOracle(v, control));
        bytes memory data = abi.encodeCall(IReportOracle.initialize, (reporter));
        oracle = ReportOracle(_behindProxy(implementation, data));
        assertEq(address(oracle), a.oracle);
    }

    /// @dev The next report, showing exactly what the books expect.
    function _report(ReportKind kind, uint64 time) internal view returns (Report memory r) {
        r.kind = kind;
        r.number = oracle.lastNumber() + 1;
        r.time = time;
        r.depositsCredited = vault.totalSent();
        r.withdrawalsExecuted = vault.totalReceived();
        _expect(r);
    }

    /// @dev Short and cash as the books expect after the fills and funding of `r`.
    function _expect(Report memory r) internal view {
        (int256 shortSize, int256 cash,) = vault.simulateReport(r);
        r.shortSize = uint256(shortSize);
        r.cash = cash;
    }

    function _hourly(uint64 hour) internal view returns (Report memory) {
        return _report(ReportKind.Hourly, hour);
    }

    function _submit(address sender, Report memory r) internal {
        vm.prank(sender);
        oracle.submit(r);
    }

    function _both(Report memory r) internal {
        _submit(operator, r);
        _submit(reporter, r);
    }

    /// @dev Value of the short of the vault at the latest price.
    function _shortValue() internal view returns (uint256) {
        (, int256 price,,,) = feed.latestRoundData();
        return Math.mulDiv(vault.book().shortSize, uint256(price), scale);
    }

    function _latestRound() internal view returns (uint80 round) {
        (round,,,,) = feed.latestRoundData();
    }

    function _held(uint256 reason) internal view returns (bool) {
        return vault.holdReasons() & reason != 0;
    }

    /// @dev Both send it; it is held for exactly these limits.
    function _expectHeld(Report memory r, uint256 limits) internal {
        assertEq(oracle.limitsBroken(r), limits);
        _both(r);
        assertEq(oracle.lastNumber(), r.number - 1, "not accepted");
        assertTrue(_held(HoldReason.REPORT_LIMIT));
        assertEq(uint256(vault.status()), uint256(Status.Held));
    }

    function _expectAccepted(Report memory r) internal {
        _both(r);
        assertEq(oracle.lastNumber(), r.number, "accepted");
        assertFalse(_held(HoldReason.REPORT_LIMIT));
    }
}
