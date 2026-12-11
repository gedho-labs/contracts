// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {console2} from "forge-std/console2.sol";

import {SystemChecks} from "./SystemChecks.sol";
import {SystemHandler} from "./SystemHandler.sol";

/// @notice What stays true in any order of what people, the operator, the reporters and the market do.
/// forge-config: default.invariant.runs = 1000
/// forge-config: default.invariant.shrink-run-limit = 50
contract SystemInvariantTest is SystemChecks {
    function setUp() public override {
        super.setUp();
        handler.aim([extension, windDown], _selectors("ExtensionSize"), _selectors("WindDownSize"));
        bytes4[] memory selectors = new bytes4[](19);
        selectors[0] = SystemHandler.hour.selector;
        selectors[1] = SystemHandler.enter.selector;
        selectors[2] = SystemHandler.leave.selector;
        selectors[3] = SystemHandler.cancel.selector;
        selectors[4] = SystemHandler.claimAll.selector;
        selectors[5] = SystemHandler.runRound.selector;
        selectors[6] = SystemHandler.finishRound.selector;
        selectors[7] = SystemHandler.money.selector;
        selectors[8] = SystemHandler.position.selector;
        selectors[9] = SystemHandler.series.selector;
        selectors[10] = SystemHandler.split.selector;
        selectors[11] = SystemHandler.merge.selector;
        selectors[12] = SystemHandler.redeem.selector;
        selectors[13] = SystemHandler.wait.selector;
        selectors[14] = SystemHandler.spike.selector;
        selectors[15] = SystemHandler.direct.selector;
        selectors[16] = SystemHandler.late.selector;
        selectors[17] = SystemHandler.wrongReport.selector;
        selectors[18] = SystemHandler.exceptional.selector;
        targetSelector(FuzzSelector(address(handler), selectors));
        targetContract(address(handler));
    }

    /// @dev Every function of a contract of code, except the one view that needs no vault.
    function _selectors(string memory name) internal view returns (bytes4[] memory list) {
        string memory json = vm.readFile(string.concat("out/", name, ".sol/", name, ".json"));
        string[] memory signatures = vm.parseJsonKeys(json, ".methodIdentifiers");
        list = new bytes4[](signatures.length);
        uint256 n;
        for (uint256 i; i < signatures.length; ++i) {
            if (keccak256(bytes(signatures[i])) == keccak256("DOMAIN_SEPARATOR()")) continue;
            list[n++] = bytes4(keccak256(bytes(signatures[i])));
        }
        assembly ("memory-safe") {
            mstore(list, n)
        }
    }

    /// @dev Short, so that series end and settle within one random order.
    function _seriesLength() internal pure override returns (uint256) {
        return 1 days;
    }

    function invariant_everyFailureHasARule() public view {
        _everyFailureHasARule();
    }

    function invariant_roundsAndSettlementsKeepThePrice() public view {
        _roundsAndSettlementsKeepThePrice();
    }

    function invariant_asManyFixAsYield() public view {
        _asManyFixAsYield();
    }

    function invariant_lockedSharesCoverThePacks() public view {
        _lockedSharesCoverThePacks();
    }

    function invariant_fixAndYieldMakeThePack() public view {
        _fixAndYieldMakeThePack();
    }

    function invariant_boxCoversTheYield() public view {
        _boxCoversTheYield();
    }

    function invariant_noBoxIsNegative() public view {
        _noBoxIsNegative();
    }

    function invariant_vaultHoldsItsCash() public view {
        _vaultHoldsItsCash();
    }

    function invariant_assetFollowsTheShort() public view {
        _assetFollowsTheShort();
    }

    function invariant_priceMovesOnlyTheGap() public {
        _priceMovesOnlyTheGap();
    }

    function invariant_onlyOwnersGetMoney() public view {
        _onlyOwnersGetMoney();
    }

    function invariant_roundingFavoursTheVault() public view {
        _roundingFavoursTheVault();
    }

    function invariant_feeIsCountedOnce() public view {
        _feeIsCountedOnce();
    }

    function afterInvariant() public view {
        console2.log("status", uint8(vault.status()), "holds", vault.holdReasons());
        uint256[] memory open = vault.openCommands();
        for (uint256 i; i < open.length; ++i) {
            console2.log("open command", open[i], uint8(vault.command(open[i]).kind));
            console2.log("  by contract", vault.command(open[i]).sentByContract);
        }
        console2.log("open round", queue.openRound(), "series", series.currentSeries());
        console2.log("liquidations", handler.liquidations());
        bytes32[24] memory names = [
            bytes32("hour reported"),
            "entry requested",
            "exit requested",
            "round closed",
            "round final",
            "late round final",
            "entry claimed",
            "exit claimed",
            "series opened",
            "settled",
            "split done",
            "merge done",
            "position started",
            "guard",
            "sold after trigger",
            "closed again",
            "deleveraged",
            "direct refused",
            "caught up",
            "emergency exit",
            "wrong report stopped",
            "difference tolerated",
            "report held",
            "held report applied"
        ];
        for (uint256 i; i < names.length; ++i) {
            console2.log(string(abi.encodePacked(names[i])), handler.done(names[i]));
        }
        bytes32[8] memory actions = [
            bytes32("open series"),
            "settle",
            "split",
            "reset",
            "close round",
            "adjust",
            "guard",
            "reopen"
        ];
        for (uint256 i; i < actions.length; ++i) {
            console2.log(string(abi.encodePacked(actions[i])));
            console2.logBytes4(handler.lastRefusal(actions[i]));
        }
    }

    // ---------------------------------------------------------------- the actions take effect

    function test_actionsTakeEffect() public {
        handler.hour(0, 0);
        handler.enter(0, 5000e6);
        handler.enter(1, 3000e6);
        handler.hour(30_000, 100);
        handler.runRound(100);
        handler.claimAll();
        handler.series(1);
        handler.split(0, 1e18);
        handler.split(1, 3);
        handler.merge(0, 1e17);
        handler.leave(1, 50);
        handler.enter(2, 1000e6);
        handler.cancel(2, true);
        handler.hour(-30_000, -200);
        handler.runRound(50);
        handler.finishRound();
        handler.money(1);
        handler.money(2);
        handler.position(1, 100);
        handler.claimAll();

        handler.direct(0, 0);
        handler.direct(1, 1);
        handler.direct(7, 4);

        assertEq(handler.failures(), 0, "failures");
        assertEq(handler.done("direct refused"), 3, "direct calls");
        assertGe(handler.done("round final") + handler.done("late round final"), 2, "rounds");
        assertGe(handler.done("entry claimed"), 2, "entry claims");
        assertEq(handler.done("series opened"), 1, "series");
        assertGe(handler.done("split done"), 2, "splits");
        assertEq(handler.done("merge done"), 1, "merge");
        assertEq(handler.done("cancelled"), 1, "cancel");
    }
}
