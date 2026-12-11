// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {RobinhoodChain} from "../../src/config/RobinhoodChain.sol";
import {IGedhoSeries} from "../../src/interfaces/IGedhoSeries.sol";
import {ISeriesToken} from "../../src/interfaces/ISeriesToken.sol";
import {Series} from "../../src/types/GedhoTypes.sol";
import {SeriesSetup} from "./SeriesSetup.sol";

contract SeriesLengthTest is SeriesSetup {
    function _accepts(uint256 length) private {
        assertEq(_newSeries(length).seriesLength(), length);
    }

    function _refuses(uint256 length) private {
        vm.expectRevert(abi.encodeWithSelector(IGedhoSeries.BadSeriesLength.selector, length));
        this.deploy(length);
    }

    /// @dev So that the next call is the deployment, and nothing else.
    function deploy(uint256 length) external {
        _newSeries(length);
    }

    // ---------------------------------------------------------------- mainnet

    function test_mainnetTakesThirtyDays() public {
        vm.chainId(RobinhoodChain.CHAIN_ID);
        assertEq(RobinhoodChain.CHAIN_ID, 4663);
        _accepts(30 days);
    }

    function test_mainnetTakesNothingElse() public {
        vm.chainId(4663);
        _refuses(0);
        _refuses(1 hours);
        _refuses(1 days);
        _refuses(29 days);
        _refuses(30 days - 1 hours);
        _refuses(30 days - 1);
        _refuses(30 days + 1);
        _refuses(30 days + 1 hours);
        _refuses(60 days);
        _refuses(type(uint256).max);
    }

    function testFuzz_mainnet(uint256 length) public {
        vm.assume(length != 30 days);
        vm.chainId(4663);
        _refuses(length);
    }

    // ---------------------------------------------------------------- other chains

    function test_otherChainsTakeOneToThirtyDays() public {
        uint64[4] memory chains = [uint64(1), 31_337, 46_630, 4662];
        for (uint256 i; i < chains.length; ++i) {
            vm.chainId(chains[i]);
            _accepts(1 days);
            _accepts(1 days + 1 hours);
            _accepts(7 days);
            _accepts(30 days - 1 hours);
            _accepts(30 days);
        }
    }

    function test_otherChainsTakeNothingElse() public {
        uint64[4] memory chains = [uint64(1), 31_337, 46_630, 4664];
        for (uint256 i; i < chains.length; ++i) {
            vm.chainId(chains[i]);
            _refuses(0);
            _refuses(1 hours);
            _refuses(1 days - 1 hours);
            _refuses(1 days - 1);
            _refuses(1 days + 1);
            _refuses(7 days + 30 minutes);
            _refuses(30 days - 1);
            _refuses(30 days + 1);
            _refuses(30 days + 1 hours);
            _refuses(type(uint256).max);
        }
    }

    function testFuzz_otherChains(uint256 hours_) public {
        hours_ = bound(hours_, 0, 1000);
        if (hours_ >= 24 && hours_ <= 720) _accepts(hours_ * 1 hours);
        else _refuses(hours_ * 1 hours);
    }

    /// @dev Larger than what is stored of it, with a good part in the stored bits.
    function test_lengthIsNotCut() public {
        _refuses(uint256(type(uint64).max) + 1 + 7 days);
    }
}

/// @notice A series of one week, on a chain where that is allowed.
contract ShortSeriesTest is SeriesSetup {
    function _seriesLength() internal pure override returns (uint256) {
        return 7 days;
    }

    function test_maturity() public {
        (, Series memory s) = _open();
        assertEq(s.maturity, HOUR + 7 days);
        (ISeriesToken fix,) = _tokens();
        assertEq(fix.symbol(), "gFIX-ETH-24NOV2026");
        _split(alice, 1e18);
        vm.warp(HOUR + 7 days);
        vm.expectRevert(IGedhoSeries.SeriesMatured.selector);
        _split(alice, 1e18);
    }

    function test_lengthStaysWhenTheChainChanges() public {
        vm.chainId(4663);
        assertEq(series.seriesLength(), 7 days);
        (, Series memory s) = _open();
        assertEq(s.maturity, HOUR + 7 days);
    }
}

/// @notice The shortest series. Two of them never end on the same day.
contract ShortestSeriesTest is SeriesSetup {
    function _seriesLength() internal pure override returns (uint256) {
        return 1 days;
    }

    function test_namesOfTwoSeries() public {
        (, Series memory first) = _open();
        _mature();
        series.settle();
        vault.setReadyForSeries(true);
        (, Series memory second) = _open();
        assertEq(second.maturity, first.maturity + 1 days);
        assertEq(ISeriesToken(first.fix).symbol(), "gFIX-ETH-18NOV2026");
        assertEq(ISeriesToken(second.fix).symbol(), "gFIX-ETH-19NOV2026");
    }
}
