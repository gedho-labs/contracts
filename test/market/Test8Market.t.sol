// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {SeriesPacksInvariantTest} from "../invariant/SeriesPacks.t.sol";
import {SettlementInvariantTest} from "../invariant/Settlement.t.sol";
import {VaultBookInRoundInvariantTest, VaultBookInvariantTest} from "../invariant/VaultBook.t.sol";
import {SeriesMergeTest} from "../series/SeriesMerge.t.sol";
import {SeriesRedeemTest} from "../series/SeriesRedeem.t.sol";
import {SeriesSettleTest} from "../series/SeriesSettle.t.sol";
import {SeriesSplitTest} from "../series/SeriesSplit.t.sol";
import {SeriesValuesTest} from "../series/SeriesValues.t.sol";
import {VaultBooksTest} from "../vault/VaultBooks.t.sol";
import {VaultCollectTest} from "../vault/VaultCollect.t.sol";
import {VaultCommandsTest} from "../vault/VaultCommands.t.sol";
import {VaultDepositsTest} from "../vault/VaultDeposits.t.sol";
import {VaultEntryTest} from "../vault/VaultEntry.t.sol";
import {VaultEntryFinalizeTest} from "../vault/VaultEntryFinalize.t.sol";
import {VaultExitTest} from "../vault/VaultExit.t.sol";
import {VaultFundingTest} from "../vault/VaultFunding.t.sol";
import {VaultQueueTicketsTest} from "../vault/VaultQueueTickets.t.sol";
import {VaultSeedTest} from "../vault/VaultSeed.t.sol";
import {VaultSettlementTest} from "../vault/VaultSettlement.t.sol";
import {VaultSettlementCollectTest} from "../vault/VaultSettlementCollect.t.sol";
import {VaultSettlementTicketsTest} from "../vault/VaultSettlementTickets.t.sol";
import {VaultSweepTest} from "../vault/VaultSweep.t.sol";
import {MarketSetup} from "./MarketSetup.sol";

/// @notice The tests of the vault and the series run again for the market of test/fixtures/TEST8.json.
abstract contract Test8 is MarketSetup {
    constructor() {
        isTest8 = true;
    }

    /// @dev The inherited tests really run for this market.
    function test_isTheMarketOfEightDecimals() public view {
        assertEq(terms.label, "TST");
        assertEq(asset.decimals(), 8);
        assertEq(unit, 1e8);
    }
}

contract Test8VaultBooksTest is VaultBooksTest, Test8 {}

contract Test8VaultCollectTest is VaultCollectTest, Test8 {}

contract Test8VaultCommandsTest is VaultCommandsTest, Test8 {}

contract Test8VaultDepositsTest is VaultDepositsTest, Test8 {}

contract Test8VaultEntryTest is VaultEntryTest, Test8 {}

contract Test8VaultEntryFinalizeTest is VaultEntryFinalizeTest, Test8 {}

contract Test8VaultExitTest is VaultExitTest, Test8 {}

contract Test8VaultFundingTest is VaultFundingTest, Test8 {}

contract Test8VaultQueueTicketsTest is VaultQueueTicketsTest, Test8 {}

contract Test8VaultSeedTest is VaultSeedTest, Test8 {}

contract Test8VaultSettlementTest is VaultSettlementTest, Test8 {}

contract Test8VaultSettlementCollectTest is VaultSettlementCollectTest, Test8 {}

contract Test8VaultSettlementTicketsTest is VaultSettlementTicketsTest, Test8 {}

contract Test8VaultSweepTest is VaultSweepTest, Test8 {}

contract Test8SeriesMergeTest is SeriesMergeTest, Test8 {}

contract Test8SeriesRedeemTest is SeriesRedeemTest, Test8 {}

contract Test8SeriesSettleTest is SeriesSettleTest, Test8 {}

contract Test8SeriesSplitTest is SeriesSplitTest, Test8 {}

contract Test8SeriesValuesTest is SeriesValuesTest, Test8 {}

contract Test8VaultBookInvariantTest is VaultBookInvariantTest, Test8 {}

contract Test8VaultBookInRoundInvariantTest is VaultBookInRoundInvariantTest, Test8 {}

contract Test8SeriesPacksInvariantTest is SeriesPacksInvariantTest, Test8 {}

/// forge-config: default.invariant.runs = 128
/// forge-config: default.invariant.depth = 128
contract Test8SettlementInvariantTest is SettlementInvariantTest, Test8 {}
