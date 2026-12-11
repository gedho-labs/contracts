// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {GedhoParameters as P} from "../config/GedhoParameters.sol";
import {TicketMath} from "../libraries/TicketMath.sol";
import {Status} from "../types/GedhoTypes.sol";
import {VaultState, WindDownShare} from "../types/VaultState.sol";
import {WindDownStart} from "./WindDownStart.sol";

/// @notice After the start, anyone shares what arrived among all shares, and every owner claims its part.
abstract contract WindDownShares is WindDownStart {
    using SafeERC20 for IERC20;

    /// @dev Asset per share is kept with 18 more decimals, so that an asset of few decimals is not lost.
    uint256 private constant ASSET_PER_SHARE_SCALE = 1e36;

    // ---------------------------------------------------------------- sharing

    /// @dev Money of the queue and the series is paid first. Everything else that is in the vault and not
    /// owed to a share yet is shared, also what others sent. After 30 days so is the asset.
    function windDownDistribute()
        external
        override
        onlyVault
        nonReentrant
        returns (uint256 usdg, uint256 asset)
    {
        _requireWindDown();
        VaultState storage s = _state();
        _fetchPending();
        uint256 arrived = Math.saturatingSub(USDG.balanceOf(address(this)), _cash());
        TicketMath.Arrival memory a = TicketMath.collect(s, arrived, 0);
        if (a.amount != 0) emit WithdrawalReceived(a.amount, s.totalReceived);
        if (a.toSeries != 0) _paySeries(a.seriesId, a.toSeries);
        if (a.toQueue != 0) _payQueue(a.toQueue, a.filled, a.parts);
        // The rest stays while more tickets wait than one call fills.
        if (s.seriesTicket == 0 && s.queueTickets.head == s.queueTickets.ids.length) {
            usdg = arrived - a.amount;
        }
        if (_assetShared()) {
            asset = Math.saturatingSub(
                ASSET.balanceOf(address(this)), s.windDownAsset - s.windDownAssetPaid
            );
            s.vault.asset = 0;
        }
        if (usdg == 0 && asset == 0) return (0, 0);
        s.windDownUsdg += usdg;
        s.windDownAsset += asset;
        (uint256 usdgPerShare, uint256 assetPerShare) = _perShare();
        emit WindDownReceived(usdg, asset, usdgPerShare, assetPerShare);
    }

    /// @dev What a share earned does not depend on when it is burned.
    function windDownClaim(uint256 shares)
        external
        override
        onlyVault
        nonReentrant
        returns (uint256 usdg, uint256 asset)
    {
        _requireWindDown();
        VaultState storage s = _state();
        WindDownShare storage w = s.windDownShares[msg.sender];
        if (shares != 0) {
            _burn(msg.sender, shares);
            w.burned += shares;
        }
        (uint256 usdgPerShare, uint256 assetPerShare) = _perShare();
        usdg = Math.mulDiv(w.burned, usdgPerShare, P.SHARE_PRICE_SCALE) - w.usdg;
        asset = Math.mulDiv(w.burned, assetPerShare, ASSET_PER_SHARE_SCALE) - w.asset;
        w.usdg += usdg;
        w.asset += asset;
        s.windDownUsdgPaid += usdg;
        s.windDownAssetPaid += asset;
        emit WindDownClaimed(msg.sender, shares, usdg, asset);
        if (usdg != 0) USDG.safeTransfer(msg.sender, usdg);
        if (asset != 0) ASSET.safeTransfer(msg.sender, asset);
    }

    function windDownPerShare() external view override onlyVault returns (uint256, uint256) {
        return _perShare();
    }

    function _perShare() private view returns (uint256 usdg, uint256 asset) {
        VaultState storage s = _state();
        uint256 supply = s.windDownSupply;
        if (supply == 0) return (0, 0);
        usdg = Math.mulDiv(s.windDownUsdg, P.SHARE_PRICE_SCALE, supply);
        asset = Math.mulDiv(s.windDownAsset, ASSET_PER_SHARE_SCALE, supply);
    }

    function _assetShared() internal view returns (bool) {
        return block.timestamp >= _state().windDownAt + P.WIND_DOWN_ASSET_AFTER;
    }

    function _requireWindDown() internal view {
        Status base = _state().baseStatus;
        if (base != Status.WindDown) revert StatusForbids(_status());
    }
}
