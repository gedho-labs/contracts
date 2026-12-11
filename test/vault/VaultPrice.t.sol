// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IVaultErrors} from "../../src/interfaces/IGedhoVault.sol";
import {IUniswapV3Pool} from "../../src/interfaces/IUniswapV3.sol";
import {HoldReason} from "../../src/types/GedhoTypes.sol";
import {MockToken} from "../mocks/MockToken.sol";
import {VaultSetup} from "./VaultSetup.sol";

/// @notice assetPrice(): Chainlink at most `maxPriceAge` (25 hours) old, and at most
/// `twapToleranceBps` (1%) from the average of the pool over 10 minutes. Chainlink and the pool start
/// at 1,600 USD. Run with USDG as either token of the pool.
abstract contract VaultPriceTest is VaultSetup {
    uint256 internal constant PRICE = 1600e8;

    function setUp() public override {
        super.setUp();
        vault.useRealPrice();
    }

    function test_chainlinkNearThePool() public view {
        assertEq(vault.assetPrice(), PRICE);
        assertEq(vault.holdReasons() & HoldReason.PRICE, 0);
    }

    // ---------------------------------------------------------------- age

    function test_chainlinkAtMostMaxPriceAgeOld() public {
        uint256 updatedAt = vm.getBlockTimestamp();
        vm.warp(updatedAt + terms.maxPriceAge);
        assertEq(vault.assetPrice(), PRICE);

        vm.warp(updatedAt + terms.maxPriceAge + 1);
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.PriceStale.selector, updatedAt));
        vault.assetPrice();
        assertEq(vault.holdReasons() & HoldReason.PRICE, HoldReason.PRICE);

        feed.push(int256(PRICE));
        assertEq(vault.assetPrice(), PRICE);
    }

    function test_chainlinkNotPositiveIsStale() public {
        feed.push(0);
        vm.expectRevert(
            abi.encodeWithSelector(IVaultErrors.PriceStale.selector, vm.getBlockTimestamp())
        );
        vault.assetPrice();
        feed.push(-1);
        vm.expectRevert(
            abi.encodeWithSelector(IVaultErrors.PriceStale.selector, vm.getBlockTimestamp())
        );
        vault.assetPrice();
    }

    function test_chainlinkFailingIsStale() public {
        feed.setBroken(true);
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.PriceStale.selector, 0));
        vault.assetPrice();
        assertEq(vault.holdReasons() & HoldReason.PRICE, HoldReason.PRICE);
    }

    // ---------------------------------------------------------------- pool

    /// @dev Ten minutes at a price: the average is that price, up to one tick (0.01%).
    function test_poolWithinTolerance() public {
        pool.setPrice(PRICE * 10_090 / 10_000);
        vm.warp(vm.getBlockTimestamp() + 10 minutes);
        assertEq(vault.assetPrice(), PRICE);
        pool.setPrice(PRICE * 9910 / 10_000);
        vm.warp(vm.getBlockTimestamp() + 10 minutes);
        assertEq(vault.assetPrice(), PRICE);
    }

    function test_poolBeyondToleranceDeviates() public {
        pool.setPrice(PRICE * 10_110 / 10_000);
        vm.warp(vm.getBlockTimestamp() + 10 minutes);
        feed.push(int256(PRICE));
        vm.expectPartialRevert(IVaultErrors.PriceDeviates.selector);
        vault.assetPrice();
        assertEq(vault.holdReasons() & HoldReason.PRICE, HoldReason.PRICE);

        pool.setPrice(PRICE * 9890 / 10_000);
        vm.warp(vm.getBlockTimestamp() + 10 minutes);
        feed.push(int256(PRICE));
        vm.expectPartialRevert(IVaultErrors.PriceDeviates.selector);
        vault.assetPrice();
    }

    /// @dev A price pushed in this block weighs nothing yet. Held for a minute it moves the average a
    /// tenth of the way; held for two, beyond 1%.
    function test_poolManipulationMovesTheAverageSlowly() public {
        pool.setPrice(PRICE * 11_000 / 10_000);
        assertEq(vault.assetPrice(), PRICE);

        vm.warp(vm.getBlockTimestamp() + 1 minutes);
        assertEq(vault.assetPrice(), PRICE);
        vm.warp(vm.getBlockTimestamp() + 1 minutes);
        vm.expectPartialRevert(IVaultErrors.PriceDeviates.selector);
        vault.assetPrice();
    }

    /// @dev A pool without ten minutes of history, or that fails, has no average.
    function test_poolWithoutAverage() public {
        vm.mockCallRevert(
            address(pool), abi.encodeWithSelector(IUniswapV3Pool.observe.selector), "OLD"
        );
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.PriceDeviates.selector, PRICE, 0));
        vault.assetPrice();
        assertEq(vault.holdReasons() & HoldReason.PRICE, HoldReason.PRICE);
    }
}

contract VaultPriceUsdgToken0Test is VaultPriceTest {
    function _newUsdg() internal override returns (MockToken) {
        deployCodeTo("MockToken.sol:MockToken", abi.encode("USDG", uint8(6)), address(0x1001));
        return MockToken(address(0x1001));
    }

    function test_usdgIsToken0() public view {
        assertEq(pool.token0(), address(usdg));
    }
}

contract VaultPriceUsdgToken1Test is VaultPriceTest {
    function _newUsdg() internal override returns (MockToken) {
        address at = address(type(uint160).max - 1);
        deployCodeTo("MockToken.sol:MockToken", abi.encode("USDG", uint8(6)), at);
        return MockToken(at);
    }

    function test_usdgIsToken1() public view {
        assertEq(pool.token1(), address(usdg));
    }
}
