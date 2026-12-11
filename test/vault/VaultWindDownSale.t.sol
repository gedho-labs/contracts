// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {GedhoParameters as P} from "../../src/config/GedhoParameters.sol";
import {IVaultErrors, IVaultEvents} from "../../src/interfaces/IGedhoVault.sol";
import {Status} from "../../src/types/GedhoTypes.sol";
import {VaultPositionSetup} from "./VaultPositionSetup.sol";

/// @notice In the first 30 days anyone sells the asset of the vault in parts, near Chainlink.
contract VaultWindDownSaleTest is VaultPositionSetup {
    /// @dev After 14 days without a report, with Chainlink and the pool at 1,600 USD again.
    function _windDown() internal {
        vm.warp(vault.seededAt() / 1 hours * 1 hours + P.WIND_DOWN_AFTER + 1);
        vault.startWindDown();
        _move(1600);
    }

    function test_onlyInTheWindDown() public {
        vm.expectRevert(abi.encodeWithSelector(IVaultErrors.StatusForbids.selector, Status.Normal));
        vault.windDownSell(1e18, 0);
    }

    function test_sellsInPartsAndShares() public {
        _windDown();
        uint256 held = vault.book().asset;
        uint256 part = held / 4;
        uint256 least = Math.mulDiv(
            part,
            1600e8 * (10_000 - uint256(terms.swapToleranceBps)),
            scale * 10_000,
            Math.Rounding.Ceil
        );
        vm.prank(stranger);
        uint256 usdgOut = vault.windDownSell(part, 0);
        assertGe(usdgOut, least);
        assertEq(vault.book().asset, held - part);
        assertEq(vault.book().capitalCash, 0, "the USDG is not booked");

        vault.windDownSell(type(uint256).max, 0);
        assertEq(vault.book().asset, 0);
        vm.expectRevert(IVaultErrors.NothingToDo.selector);
        vault.windDownSell(1, 0);
        (uint256 shared,) = vault.windDownDistribute();
        assertGe(shared, usdgOut);
    }

    function test_emitsASwapWithoutCommand() public {
        _windDown();
        vm.expectEmit(true, true, false, false, address(vault));
        emit IVaultEvents.Swapped(0, true, 1e17, 0, 0);
        vault.windDownSell(1e17, 0);
    }

    /// @dev The caller can ask for more than the worst price, never for less.
    function test_minimumOfTheCaller() public {
        _windDown();
        vm.expectRevert();
        vault.windDownSell(1e17, 1e12);
    }

    /// @dev Without a good price nothing is sold. After 30 days the asset is shared instead.
    function test_withoutChainlinkTheAssetWaitsFor30Days() public {
        _windDown();
        feed.setBroken(true);
        vm.expectRevert();
        vault.windDownSell(1e17, 0);

        uint256 held = asset.balanceOf(address(vault));
        vm.warp(vault.seededAt() / 1 hours * 1 hours + P.WIND_DOWN_AFTER + 1 + 30 days);
        vm.expectRevert(IVaultErrors.AssetShared.selector);
        vault.windDownSell(1e17, 0);
        (, uint256 shared) = vault.windDownDistribute();
        assertEq(shared, held);
    }
}
