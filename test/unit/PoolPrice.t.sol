// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Test} from "forge-std/Test.sol";

import {PoolPrice} from "../../src/libraries/PoolPrice.sol";
import {TickPrice} from "../mocks/TickPrice.sol";

contract PoolPriceTest is Test {
    /// @dev valueScale of an asset with 18 decimals: USDG (6) = asset (18) × price (8) / 1e20.
    uint256 internal constant SCALE = 1e20;

    /// @dev Same as the slow price of the mock pool, for both orders of the tokens.
    function testFuzz_usdAt_matchesTickPrice(int24 tick, bool assetIsToken0) public pure {
        // Prices that fit 8 decimals for 18 decimals: about 1e-6 USD to 1e14 USD.
        tick = int24(bound(tick, -400_000, 400_000));
        uint256 slow = TickPrice.usdOf(TickPrice.sqrtAt(tick), assetIsToken0);
        uint256 fast = PoolPrice.usdAt(tick, assetIsToken0, SCALE);
        // The mock squares the square root of the price, which loses more than this library.
        assertApproxEqRel(fast, slow, 1e6, "price"); // 1e-12
    }

    function test_usdAt_knownPrices() public pure {
        assertEq(PoolPrice.usdAt(0, true, SCALE), SCALE, "tick 0");
        assertEq(PoolPrice.usdAt(0, false, SCALE), SCALE, "tick 0, asset token1");
        // 1.0001 USDG unit for one asset unit, and the inverse.
        assertApproxEqAbs(PoolPrice.usdAt(1, true, SCALE), SCALE * 10_001 / 10_000, 1, "tick 1");
        assertApproxEqAbs(PoolPrice.usdAt(-1, false, SCALE), SCALE * 10_001 / 10_000, 1, "tick -1");
        // WETH/USDG near 1,600 USD: 1.0001^tick × 1e12 = 1600 at tick about -202,543 (WETH token0).
        uint256 usd = PoolPrice.usdAt(-202_543, true, SCALE);
        assertApproxEqRel(usd, 1600e8, 1e14, "1600"); // 0.01%, one tick
        assertApproxEqRel(PoolPrice.usdAt(202_543, false, SCALE), usd, 1e3, "mirrored");
    }

    /// @dev One tick is 0.01%, visible in 8 decimals from 1 USD up: tick -276,324 for the asset as
    /// token0, and +276,324 as token1.
    function testFuzz_usdAt_monotone(int24 tick) public pure {
        tick = int24(bound(tick, -276_000, 399_999));
        assertGt(PoolPrice.usdAt(tick + 1, true, SCALE), PoolPrice.usdAt(tick, true, SCALE));
        assertLt(PoolPrice.usdAt(-tick, false, SCALE), PoolPrice.usdAt(-tick - 1, false, SCALE));
    }

    function test_usdAt_outsideTicksIsZero() public pure {
        assertEq(PoolPrice.usdAt(887_273, true, SCALE), 0);
        assertEq(PoolPrice.usdAt(-887_273, false, SCALE), 0);
        assertGt(PoolPrice.usdAt(887_272, true, SCALE), 0);
        // Rounded down to nothing.
        assertEq(PoolPrice.usdAt(-887_272, true, 1), 0);
    }

    function test_usdAt_extremesDoNotOverflow() public pure {
        PoolPrice.usdAt(887_272, true, SCALE);
        PoolPrice.usdAt(-887_272, false, SCALE);
        PoolPrice.usdAt(-887_272, true, SCALE);
        PoolPrice.usdAt(887_272, false, SCALE);
    }

    function test_meanTick_roundsDown() public pure {
        assertEq(PoolPrice.meanTick(0, 6000, 600), 10);
        assertEq(PoolPrice.meanTick(0, 6001, 600), 10);
        assertEq(PoolPrice.meanTick(0, -6000, 600), -10);
        assertEq(PoolPrice.meanTick(0, -6001, 600), -11);
        assertEq(PoolPrice.meanTick(-100, -100, 600), 0);
    }

    function testFuzz_meanTick_isFloor(int56 before, int24 tick, uint16 extra) public pure {
        before = int56(bound(before, -1e15, 1e15));
        uint32 window = 600;
        extra = uint16(bound(extra, 0, window - 1));
        int56 now_ = before + int56(tick) * int56(uint56(window)) + int56(uint56(extra));
        assertEq(PoolPrice.meanTick(before, now_, window), tick);
    }
}
