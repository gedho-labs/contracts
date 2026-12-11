// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {GedhoParameters as P} from "../../src/config/GedhoParameters.sol";
import {ISeriesToken} from "../../src/interfaces/ISeriesToken.sol";
import {IZkLighter} from "../../src/interfaces/IZkLighter.sol";
import {Series} from "../../src/types/GedhoTypes.sol";
import {SeriesSetup} from "./SeriesSetup.sol";

/// @notice Owners of FV, Fix and Yield claim, merge and redeem in any order while money arrives. What each
/// gets in the end follows from what it held, never from when it acted (I11, T4), the locked FV always
/// covers the redeemed packs, and no USDG leaves to anyone but an owner (I8).
contract SeriesWindDownOrderTest is SeriesSetup {
    address internal erin = makeAddr("gedho.erin");
    address[3] internal owners;
    ISeriesToken internal fix;
    ISeriesToken internal yield;
    uint256 internal shared;

    function _windDown(uint256 seed) internal {
        owners = [alice, bob, erin];
        _openAt(1e18 + seed % 0.5e18);
        _split(alice, 6000e18);
        (fix, yield) = _tokens();
        // Fix, Yield and FV spread unevenly, so that most owners hold unequal parts.
        vm.startPrank(alice);
        fix.transfer(bob, 1000e18 + seed % 1000e18);
        yield.transfer(erin, 2500e18 + seed % 1500e18);
        yield.transfer(bob, 700e18);
        vault.transfer(erin, 1000e18 + seed % 900e18);
        vm.stopPrank();
        vault.setFundingIndex(series.seriesInfo(1).indexAtOpen + int256(seed % 0.02e18));
        vm.mockCall(
            address(lighter),
            abi.encodeWithSelector(IZkLighter.desertMode.selector),
            abi.encode(true)
        );
        vault.startWindDown();
    }

    function _arrive(uint256 amount) internal {
        usdg.mint(address(vault), amount);
        (uint256 got,) = vault.windDownDistribute();
        shared += got;
    }

    /// @dev Burns and redeems everything that is left.
    function _finish(address owner) internal {
        vm.startPrank(owner);
        series.windDownRedeem(fix.balanceOf(owner), yield.balanceOf(owner));
        vault.windDownClaim(vault.balanceOf(owner));
        vm.stopPrank();
    }

    /// @dev Holdings at the start of the wind-down, and what they are worth at the end.
    struct Holding {
        uint256 shares;
        uint256 fix;
        uint256 yield;
    }

    function _holdings() internal view returns (Holding[3] memory h) {
        for (uint256 i; i < 3; ++i) {
            h[i] = Holding(
                vault.balanceOf(owners[i]), fix.balanceOf(owners[i]), yield.balanceOf(owners[i])
            );
        }
    }

    /// @dev What a holding is worth when all money has arrived, by the formulas of the wind-down. A pair
    /// that merges is worth no more than the same pair redeemed, so merges only lower this bound by
    /// rounding.
    function _worth(Holding memory h) internal view returns (uint256) {
        (uint256 perShare,) = vault.windDownPerShare();
        Series memory s = series.seriesInfo(1);
        uint256 pack = Math.mulDiv(s.sharesPerPack, perShare, P.SHARE_UNIT);
        uint256 yieldPart = Math.min(s.yieldLimit, pack);
        return Math.mulDiv(h.shares, perShare, P.SHARE_PRICE_SCALE)
            + (h.fix * (pack - yieldPart) + h.yield * yieldPart) / P.SHARE_PRICE_SCALE;
    }

    /// forge-config: default.fuzz.runs = 300
    function testFuzz_anyOrder(uint256 seed, uint256[24] memory steps) public {
        _windDown(seed);
        Holding[3] memory start = _holdings();
        uint256 seriesLocked = series.seriesInfo(1).lockedShares;
        _arrive(0);

        for (uint256 i; i < steps.length; ++i) {
            uint256 step = steps[i];
            address owner = owners[step % 3];
            uint256 kind = step / 3 % 4;
            uint256 amount = step >> 8;
            vm.startPrank(owner);
            if (kind == 0) {
                vm.stopPrank();
                _arrive(amount % 3000e6);
                continue;
            } else if (kind == 1) {
                uint256 pair = Math.min(fix.balanceOf(owner), yield.balanceOf(owner));
                if (pair != 0) series.merge(amount % pair + 1, owner);
            } else if (kind == 2) {
                uint256 f = fix.balanceOf(owner);
                uint256 y = yield.balanceOf(owner);
                series.windDownRedeem(f == 0 ? 0 : amount % f, y == 0 ? 0 : (amount >> 1) % y);
            } else {
                uint256 b = vault.balanceOf(owner);
                vault.windDownClaim(b == 0 ? 0 : amount % (b + 1));
            }
            vm.stopPrank();
            Series memory s = series.seriesInfo(1);
            uint256 needed = Math.mulDiv(
                s.sharesPerPack, Math.max(s.fixRedeemed, s.yieldRedeemed), 1e18, Math.Rounding.Ceil
            );
            assertLe(needed, seriesLocked, "locked FV covers every redeemed pack");
        }
        _arrive(5000e6);
        for (uint256 i; i < 3; ++i) {
            _finish(owners[i]);
        }

        uint256 paid;
        for (uint256 i; i < 3; ++i) {
            uint256 got = usdg.balanceOf(owners[i]);
            paid += got;
            uint256 worth = _worth(start[i]);
            // Order changes only rounding, and never in favour of the owner.
            assertLe(got, worth + 2, "never more than its holding is worth");
            assertGe(got + 3 + steps.length, worth, "never less than its holding is worth");
        }
        // Only the owners were paid, from what was shared. The series keeps at most its rounding. The money
        // in the vault before the first call was shared too.
        uint256 out = shared - usdg.balanceOf(address(vault));
        assertEq(out, paid + usdg.balanceOf(address(series)));
        assertLe(usdg.balanceOf(address(series)), 3 + steps.length);
    }
}
