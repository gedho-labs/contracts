// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {Vm} from "forge-std/Vm.sol";

import {GedhoParameters as P} from "../../src/config/GedhoParameters.sol";
import {IGedhoSeries} from "../../src/interfaces/IGedhoSeries.sol";
import {IVaultEvents} from "../../src/interfaces/IGedhoVault.sol";
import {Status} from "../../src/types/GedhoTypes.sol";
import {VaultFork} from "./VaultFork.sol";

/// @notice Counters of the Lighter contract that the vault does not read.
interface ILighterQueue {
    function verifiedPriorityRequestCount() external view returns (uint64);
    function executedPriorityRequestCount() external view returns (uint64);
}

/// @notice The collateral of the vault after Lighter stops for good, on the live Lighter. Only the
/// proof of a final balance is replaced: making one needs the whole history of Lighter.
contract VaultLighterStopForkTest is VaultFork {
    address internal constant DESERT_VERIFIER = 0x93c83bdA3A45241729Ce150C1e3677bA7389c0D0;
    bytes4 internal constant DESERT_ERROR = bytes4(keccak256("ZkLighter_DesertError()"));
    bytes32 internal constant NEW_REQUEST =
        keccak256("NewPriorityRequest(address,uint64,uint8,bytes,uint64)");

    address internal stranger = makeAddr("gedho.stranger");

    function setUp() public {
        _deployVault();
        uint256 seed = market.terms().seedDeposit;
        vm.prank(address(LIGHTER));
        USDG.transfer(admin, seed);
        vm.startPrank(admin);
        USDG.approve(address(vault), seed);
        vault.seed();
        vm.stopPrank();
    }

    // ---------------------------------------------------------------- deposits not processed

    /// @dev Lighter processed every command that waited, then stopped before it processed the deposit of
    /// the vault. Anyone hands the deposit back, and the vault takes it in the wind-down.
    function test_depositNotProcessedComesBack() public {
        _processWaitingCommands();
        vm.recordLogs();
        uint256 deposited = vault.depositCollateral();
        bytes memory pubData = _lastRequest();
        assertEq(LIGHTER.openPriorityRequestCount(), 1);
        _stop();

        bytes[] memory requests = new bytes[](1);
        requests[0] = pubData;
        vm.prank(stranger);
        LIGHTER.cancelOutstandingDepositsForDesertMode(1, requests);
        assertEq(LIGHTER.getPendingBalance(address(vault), P.LIGHTER_ASSET_USDG), deposited);

        _startWindDown();
        (uint256 shared,) = vault.windDownDistribute();
        assertEq(shared, deposited);
        assertEq(USDG.balanceOf(address(vault)), deposited);
        assertEq(LIGHTER.getPendingBalance(address(vault), P.LIGHTER_ASSET_USDG), 0);
    }

    // ---------------------------------------------------------------- final balances

    /// @dev Any account index named with the vault as owner pays the vault. That the account really is
    /// of the vault is checked by the proof, which is replaced here.
    function test_everyAccountOfTheVaultPaysTheVault() public {
        uint48 main = vault.lighterAccount();
        uint48 sub = main + 1_000_000;
        _stop();
        _acceptEveryProof();

        vm.startPrank(stranger);
        LIGHTER.performDesert(main, address(vault), P.LIGHTER_ASSET_USDG, 3e6, "");
        LIGHTER.performDesert(sub, address(vault), P.LIGHTER_ASSET_USDG, 7e6, "");
        assertEq(LIGHTER.getPendingBalance(address(vault), P.LIGHTER_ASSET_USDG), 10e6);

        vm.expectRevert(DESERT_ERROR); // one exit for each account and asset
        LIGHTER.performDesert(sub, address(vault), P.LIGHTER_ASSET_USDG, 7e6, "");

        vm.expectRevert(DESERT_ERROR); // an owner without a Lighter account is not paid
        LIGHTER.performDesert(sub + 1, stranger, P.LIGHTER_ASSET_USDG, 7e6, "");

        uint256 before = USDG.balanceOf(address(vault));
        LIGHTER.withdrawPendingBalance(address(vault), P.LIGHTER_ASSET_USDG, 10e6);
        vm.stopPrank();
        assertEq(USDG.balanceOf(address(vault)), before + 10e6);
    }

    /// @dev The whole way out: Lighter took the seed of the vault and not yet its second deposit when it
    /// stops. Anyone starts the wind-down, hands in the final balance and the deposit, and a holder of
    /// 80 of 100 shares takes 80% of all the USDG of the vault.
    function test_holderGetsTheCollateralBack() public {
        address holder = makeAddr("gedho.holder");
        vault.mint(holder, 80e18);
        uint256 seed = market.terms().seedDeposit;
        uint256 processed = seed - USDG.balanceOf(address(vault));
        _processWaitingCommands();
        vm.recordLogs();
        uint256 deposited = vault.depositCollateral();
        bytes memory pubData = _lastRequest();
        assertEq(processed + deposited, seed);
        assertEq(USDG.balanceOf(address(vault)), 0);
        _stop();
        _startWindDown();

        _acceptEveryProof();
        bytes[] memory requests = new bytes[](1);
        requests[0] = pubData;
        vm.startPrank(stranger);
        LIGHTER.performDesert(
            vault.lighterAccount(), address(vault), P.LIGHTER_ASSET_USDG, uint128(processed), ""
        );
        LIGHTER.cancelOutstandingDepositsForDesertMode(1, requests);
        (uint256 shared,) = vault.windDownDistribute();
        assertEq(shared, seed);
        (shared,) = vault.windDownDistribute();
        assertEq(shared, 0);
        vm.stopPrank();

        vm.prank(holder);
        (uint256 paid,) = vault.windDownClaim(80e18);
        assertEq(paid, seed * 80 / 100);
        assertEq(USDG.balanceOf(holder), paid);
        assertEq(USDG.balanceOf(address(vault)), seed - paid);
    }

    /// @dev While Lighter runs, a final balance cannot be handed in.
    function test_noFinalBalanceWhileLighterRuns() public {
        _acceptEveryProof();
        uint48 account = vault.lighterAccount();
        vm.prank(stranger);
        vm.expectRevert(DESERT_ERROR);
        LIGHTER.performDesert(account, address(vault), P.LIGHTER_ASSET_USDG, 1e6, "");
    }

    // ---------------------------------------------------------------- helpers

    function _stop() private {
        vm.warp(vm.getBlockTimestamp() + LIGHTER.PRIORITY_EXPIRATION());
        vm.prank(stranger);
        assertTrue(LIGHTER.activateDesertMode());
    }

    function _startWindDown() private {
        vm.mockCall(
            address(series), abi.encodeWithSelector(IGedhoSeries.beginWindDown.selector), ""
        );
        vm.expectEmit(address(vault));
        emit IVaultEvents.WindDownStarted(true, vault.totalSupply());
        vm.prank(stranger);
        vault.startWindDown();
        assertEq(uint8(vault.baseStatus()), uint8(Status.WindDown));
    }

    function _acceptEveryProof() private {
        vm.mockCall(
            DESERT_VERIFIER, abi.encodeWithSignature("Verify(bytes,uint256[])"), abi.encode(true)
        );
    }

    /// @dev The commands that wait on the live contract, the seed of the vault included, are counted as
    /// done, so that only the next one waits. The data of others is in old logs that the RPC does not
    /// serve.
    function _processWaitingCommands() private {
        uint64 executed = ILighterQueue(address(LIGHTER)).executedPriorityRequestCount();
        uint64 open = LIGHTER.openPriorityRequestCount();
        bytes32 slot = bytes32(uint256(8));
        uint256 word = uint256(vm.load(address(LIGHTER), slot));
        // Verified, executed and open, 64 bits each from the lowest. Open becomes zero.
        assertEq(uint64(word), ILighterQueue(address(LIGHTER)).verifiedPriorityRequestCount());
        assertEq(uint64(word >> 64), executed);
        assertEq(uint64(word >> 128), open);
        uint256 done = executed + open;
        word = (word >> 192 << 192) | done << 64 | done;
        vm.store(address(LIGHTER), slot, bytes32(word));
        assertEq(ILighterQueue(address(LIGHTER)).executedPriorityRequestCount(), done);
        assertEq(LIGHTER.openPriorityRequestCount(), 0);
    }

    function _lastRequest() private view returns (bytes memory pubData) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = logs.length; i > 0; --i) {
            Vm.Log memory l = logs[i - 1];
            if (l.emitter != address(LIGHTER) || l.topics[0] != NEW_REQUEST) continue;
            (,,, pubData,) = abi.decode(l.data, (address, uint64, uint8, bytes, uint64));
            return pubData;
        }
        revert("no request");
    }
}
