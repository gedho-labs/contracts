// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {
    ERC20PermitUpgradeable
} from "@openzeppelin/contracts-upgradeable/token/ERC20/extensions/ERC20PermitUpgradeable.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";

import {GedhoAccess} from "../control/GedhoAccess.sol";
import {IAggregatorV3} from "../interfaces/IAggregatorV3.sol";
import {IGedhoMarket} from "../interfaces/IGedhoMarket.sol";
import {IVaultErrors, IVaultEvents} from "../interfaces/IGedhoVault.sol";
import {IUniswapV3Factory, IUniswapV3Periphery, IUniswapV3Pool} from "../interfaces/IUniswapV3.sol";
import {IZkLighter} from "../interfaces/IZkLighter.sol";
import {StatusRules} from "../libraries/StatusRules.sol";
import {Status} from "../types/GedhoTypes.sol";
import {MarketTerms} from "../types/MarketTerms.sol";
import {VaultAddresses, VaultState} from "../types/VaultState.sol";

/// @notice The share token, the addresses and the storage of the vault. Both contracts of its code inherit
/// it, so that their storage is the same. Nothing is stored outside the slots of ERC-7201.
/// @custom:oz-upgrades-unsafe-allow state-variable-immutable
abstract contract VaultBase is
    ERC20PermitUpgradeable,
    ReentrancyGuardTransient,
    GedhoAccess,
    IVaultEvents,
    IVaultErrors
{
    using StatusRules for Status;

    /// @custom:storage-location erc7201:gedho.storage.Vault
    struct VaultStorage {
        VaultState state;
    }

    /// @dev keccak256(abi.encode(uint256(keccak256("gedho.storage.Vault")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant VAULT_STORAGE =
        0x71295d4a23789107f01982fae144fc3c3bfef278f0e4d3c1fd45ab0cd2c29d00;

    IGedhoMarket internal immutable MARKET;
    address internal immutable QUEUE;
    address internal immutable SERIES;
    address internal immutable ORACLE;
    IERC20 internal immutable USDG;
    IERC20 internal immutable ASSET;
    IZkLighter internal immutable LIGHTER;
    IAggregatorV3 internal immutable PRICE_FEED;
    address internal immutable POOL;
    address internal immutable SWAP_ROUTER;
    address internal immutable POOL_FACTORY;
    address internal immutable POSITION_MANAGER;
    uint256 internal immutable VALUE_SCALE;
    uint256 internal immutable LOT;
    uint256 internal immutable SWAP_TOLERANCE_BPS;
    uint256 internal immutable TWAP_TOLERANCE_BPS;
    uint256 internal immutable SEED_DEPOSIT;
    uint256 internal immutable SEED_COLLATERAL;
    uint256 internal immutable POSITION_TOLERANCE;
    uint256 internal immutable MAX_PRICE_AGE;
    uint256 internal immutable LIQUIDATION_MARGIN_BPS;
    uint256 internal immutable ADJUST_RISE_BPS;
    uint256 internal immutable GUARD_RISE_BPS;
    uint256 internal immutable EMERGENCY_RISE_BPS;
    uint256 internal immutable CONTRACT_ORDER_TOLERANCE_BPS;
    /// @dev Follows from ASSET and USDG.
    bool internal immutable ASSET_IS_TOKEN0;

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor(VaultAddresses memory a) GedhoAccess(a.control) {
        MarketTerms memory t = a.market.terms();
        MARKET = a.market;
        QUEUE = a.queue;
        SERIES = a.series;
        ORACLE = a.oracle;
        USDG = IERC20(a.market.usdg());
        ASSET = IERC20(t.asset);
        LIGHTER = IZkLighter(a.lighter);
        PRICE_FEED = IAggregatorV3(t.priceFeed);
        POOL = t.pool;
        SWAP_ROUTER = a.swapRouter;
        POOL_FACTORY = a.poolFactory;
        POSITION_MANAGER = a.positionManager;
        VALUE_SCALE = a.market.valueScale();
        LOT = a.market.shortLot();
        SWAP_TOLERANCE_BPS = t.swapToleranceBps;
        TWAP_TOLERANCE_BPS = t.twapToleranceBps;
        SEED_DEPOSIT = t.seedDeposit;
        SEED_COLLATERAL = t.seedCollateral;
        POSITION_TOLERANCE = t.positionTolerance;
        MAX_PRICE_AGE = t.maxPriceAge;
        LIQUIDATION_MARGIN_BPS = t.liquidationMarginBps;
        ADJUST_RISE_BPS = t.adjustRiseBps;
        GUARD_RISE_BPS = t.guardRiseBps;
        EMERGENCY_RISE_BPS = t.emergencyRiseBps;
        CONTRACT_ORDER_TOLERANCE_BPS = t.contractOrderToleranceBps;
        ASSET_IS_TOKEN0 = t.asset < address(USDG);
        _checkPool(t);
    }

    /// @dev The router finds its pool through its factory, and the price is read from the pool of the
    /// market: both must be the same pool.
    function _checkPool(MarketTerms memory t) private view {
        uint24 fee = IUniswapV3Pool(t.pool).fee();
        if (
            IUniswapV3Periphery(SWAP_ROUTER).factory() != POOL_FACTORY
                || IUniswapV3Factory(POOL_FACTORY).getPool(t.asset, address(USDG), fee) != t.pool
        ) revert WrongPool(t.pool);
    }

    function _state() internal pure returns (VaultState storage s) {
        assembly ("memory-safe") {
            s.slot := VAULT_STORAGE
        }
    }

    modifier onlyQueue() {
        if (msg.sender != QUEUE) revert NotQueue();
        _;
    }

    modifier onlyOracle() {
        if (msg.sender != ORACLE) revert NotOracle();
        _;
    }

    /// @dev The values above, which both contracts of the code of the vault must share.
    function _fingerprint() internal view returns (bytes32) {
        bytes memory addresses = abi.encode(
            MARKET,
            CONTROL,
            QUEUE,
            SERIES,
            ORACLE,
            USDG,
            ASSET,
            LIGHTER,
            PRICE_FEED,
            POOL,
            SWAP_ROUTER,
            POOL_FACTORY,
            POSITION_MANAGER
        );
        bytes memory numbers = abi.encode(
            VALUE_SCALE,
            LOT,
            SWAP_TOLERANCE_BPS,
            TWAP_TOLERANCE_BPS,
            SEED_DEPOSIT,
            SEED_COLLATERAL,
            POSITION_TOLERANCE,
            MAX_PRICE_AGE,
            LIQUIDATION_MARGIN_BPS,
            ADJUST_RISE_BPS,
            GUARD_RISE_BPS,
            EMERGENCY_RISE_BPS,
            CONTRACT_ORDER_TOLERANCE_BPS
        );
        return keccak256(abi.encode(addresses, numbers));
    }

    /// @dev FV moves between users only without a pause.
    function _update(address from, address to, uint256 value) internal virtual override {
        _checkTransfer(from, to, address(this), QUEUE, SERIES);
        super._update(from, to, value);
    }

    function _requireNotWindDown() internal view {
        _state().baseStatus.requireNotWindDown();
    }
}
