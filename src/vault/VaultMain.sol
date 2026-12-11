// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {GedhoUpgradeable} from "../control/GedhoUpgradeable.sol";
import {MarketUpgradeable} from "../control/MarketUpgradeable.sol";
import {IGedhoUpgradeable} from "../interfaces/IGedhoControl.sol";
import {IGedhoMarket} from "../interfaces/IGedhoMarket.sol";
import {IVaultMain, IVaultWindDown} from "../interfaces/IGedhoVault.sol";
import {ILighterCodec} from "../interfaces/ILighterCodec.sol";
import {BookMath} from "../libraries/BookMath.sol";
import {TokenNames} from "../libraries/TokenNames.sol";
import {Book, Command, Status} from "../types/GedhoTypes.sol";
import {VaultState} from "../types/VaultState.sol";
import {VaultReports} from "./VaultReports.sol";

/// @notice What the vault answers itself: the books, the status and the commands that other contracts
/// read, and the FV token. Only this contract of the code of the vault is upgradeable; the extension and
/// the code of the wind-down change with it.
/// @custom:oz-upgrades-unsafe-allow state-variable-immutable delegatecall
abstract contract VaultMain is VaultReports, MarketUpgradeable {
    using BookMath for Book;

    /// @dev Code of the functions that are not here. A new one comes with an upgrade.
    address private immutable EXTENSION;
    address private immutable WIND_DOWN;

    /// @param extension_ Built for the address of the proxy and with the same values. So is `windDown_`.
    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor(address extension_, address windDown_) {
        EXTENSION = extension_;
        WIND_DOWN = windDown_;
    }

    function initialize(address codec_) external override initializer {
        string memory label = MARKET.label();
        __ERC20_init(TokenNames.vaultName(label), TokenNames.vaultSymbol(label));
        __ERC20Permit_init(TokenNames.vaultName(label));
        address codecMarket = address(ILighterCodec(codec_).market());
        if (codecMarket != address(MARKET)) revert WrongMarket(codecMarket);
        VaultState storage s = _state();
        s.codec = codec_;
        s.baseStatus = Status.NoShort;
        _checkExtension(EXTENSION);
        _checkExtension(WIND_DOWN);
    }

    /// @dev Every other function runs with the code of the wind-down or of the extension, on the data and
    /// money of the vault.
    fallback() external {
        address code = _isWindDown(msg.sig) ? WIND_DOWN : EXTENSION;
        assembly ("memory-safe") {
            let free := mload(0x40)
            calldatacopy(free, 0, calldatasize())
            let ok := delegatecall(gas(), code, free, calldatasize(), 0, 0)
            returndatacopy(free, 0, returndatasize())
            if iszero(ok) { revert(free, returndatasize()) }
            return(free, returndatasize())
        }
    }

    function market() external view override returns (IGedhoMarket) {
        return MARKET;
    }

    function queue() external view override returns (address) {
        return QUEUE;
    }

    function series() external view override returns (address) {
        return SERIES;
    }

    function oracle() external view override returns (address) {
        return ORACLE;
    }

    function extension() external view override returns (address) {
        return EXTENSION;
    }

    function windDownCode() external view override returns (address) {
        return WIND_DOWN;
    }

    function _isWindDown(bytes4 selector) private pure returns (bool) {
        return selector == IVaultWindDown.startWindDown.selector
            || selector == IVaultWindDown.windDownClose.selector
            || selector == IVaultWindDown.windDownSell.selector
            || selector == IVaultWindDown.windDownWithdraw.selector
            || selector == IVaultWindDown.windDownDistribute.selector
            || selector == IVaultWindDown.windDownClaim.selector
            || selector == IVaultWindDown.windDownPerShare.selector;
    }

    // ---------------------------------------------------------------- upgrade

    function version()
        public
        pure
        virtual
        override(GedhoUpgradeable, IGedhoUpgradeable)
        returns (uint256)
    {
        return 1;
    }

    function fingerprint()
        public
        view
        virtual
        override(GedhoUpgradeable, IGedhoUpgradeable)
        returns (bytes32)
    {
        return _fingerprint();
    }

    /// @dev The other code of the new implementation must also be built for this address and these
    /// values.
    function _authorizeUpgrade(address implementation) internal virtual override {
        super._authorizeUpgrade(implementation);
        _checkExtension(IVaultMain(implementation).extension());
        _checkExtension(IVaultMain(implementation).windDownCode());
    }

    /// @dev Run here, it fails unless the code was built for this address.
    function _checkExtension(address extension_) private {
        (bool ok, bytes memory result) =
            extension_.delegatecall(abi.encodeCall(IGedhoUpgradeable.fingerprint, ()));
        if (!ok || result.length != 32 || abi.decode(result, (bytes32)) != _fingerprint()) {
            revert WrongExtension(extension_);
        }
    }

    // ---------------------------------------------------------------- books

    function book() external view override returns (Book memory) {
        return _state().vault;
    }

    function fundingIndex() external view override returns (int256) {
        return _state().fundingIndex;
    }

    function nav() external view override returns (int256) {
        return _state().vault.nav(_lastPrice(), VALUE_SCALE);
    }

    function sharePrice() external view override returns (uint256) {
        return _state().vault.sharePrice(_lastPrice(), _effectiveSupply(), VALUE_SCALE);
    }

    function assetPrice() external view virtual override returns (uint256) {
        return _assetPrice();
    }

    function readyForSeries() external view virtual override returns (bool) {
        return _readyForSeries();
    }

    function seededAt() external view override returns (uint64) {
        return _state().seededAt;
    }

    function isOperator(address account) external view override returns (bool) {
        return _state().operator[account];
    }

    // ---------------------------------------------------------------- status

    function status() external view override returns (Status) {
        return _status();
    }

    function holdReasons() external view override returns (uint256) {
        return _holdReasons();
    }

    function baseStatus() external view override returns (Status) {
        return _state().baseStatus;
    }

    // ---------------------------------------------------------------- commands

    function command(uint256 commandId) external view override returns (Command memory) {
        return _state().command[commandId];
    }

    function openCommands() external view override returns (uint256[] memory) {
        return _state().openCommands;
    }
}
