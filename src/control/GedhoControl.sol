// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {GedhoParameters as P} from "../config/GedhoParameters.sol";
import {IGedhoControl, IGedhoUpgradeable} from "../interfaces/IGedhoControl.sol";
import {GedhoUpgradeable} from "./GedhoUpgradeable.sol";

/// @notice Roles, pause, protocol fee and treasury, once for every market. It moves no money.
contract GedhoControl is GedhoUpgradeable, IGedhoControl {
    /// @custom:storage-location erc7201:gedho.storage.Control
    struct ControlState {
        address admin;
        address guardian;
        address timelock24;
        address timelock72;
        address timelock7d;
        address treasury;
        uint64 pausedUntil;
        uint256 fee;
    }

    /// @dev keccak256(abi.encode(uint256(keccak256("gedho.storage.Control")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant STORAGE =
        0x3b42796a80404b7a65324fe4e0167cfd82c0ebb7e3db6bc1d082ce13988e1b00;

    modifier onlyTimelock(address timelock) {
        if (msg.sender != timelock) revert NotTimelock();
        _;
    }

    function initialize(Roles calldata roles, uint256 fee_) external override initializer {
        ControlState storage s = _s();
        s.admin = _nonZero(roles.admin);
        s.guardian = _nonZero(roles.guardian);
        s.timelock24 = _nonZero(roles.timelock24);
        s.timelock72 = _nonZero(roles.timelock72);
        s.timelock7d = _nonZero(roles.timelock7d);
        s.treasury = _nonZero(roles.treasury);
        s.fee = _goodFee(fee_);
    }

    // ---------------------------------------------------------------- guardian and Admin

    function pause() external override {
        ControlState storage s = _s();
        if (msg.sender != s.guardian) revert NotGuardian();
        uint64 until = uint64(block.timestamp + P.PAUSE_LENGTH);
        s.pausedUntil = until;
        emit PauseStarted(msg.sender, until);
    }

    function unpause() external override {
        ControlState storage s = _s();
        if (msg.sender != s.admin) revert NotAdmin();
        s.pausedUntil = 0;
        emit PauseEnded(msg.sender);
    }

    // ---------------------------------------------------------------- timelocks

    function setGuardian(address guardian_) external override onlyTimelock(_s().timelock7d) {
        ControlState storage s = _s();
        emit GuardianChanged(s.guardian, guardian_);
        s.guardian = _nonZero(guardian_);
    }

    function setAdmin(address admin_) external override onlyTimelock(_s().timelock72) {
        ControlState storage s = _s();
        emit AdminChanged(s.admin, admin_);
        s.admin = _nonZero(admin_);
    }

    function setTimelock24(address timelock) external override onlyTimelock(_s().timelock72) {
        ControlState storage s = _s();
        emit TimelockChanged(24 hours, s.timelock24, timelock);
        s.timelock24 = _nonZero(timelock);
    }

    function setTimelock72(address timelock) external override onlyTimelock(_s().timelock72) {
        ControlState storage s = _s();
        emit TimelockChanged(72 hours, s.timelock72, timelock);
        s.timelock72 = _nonZero(timelock);
    }

    function setTimelock7d(address timelock) external override onlyTimelock(_s().timelock7d) {
        ControlState storage s = _s();
        emit TimelockChanged(7 days, s.timelock7d, timelock);
        s.timelock7d = _nonZero(timelock);
    }

    function setTreasury(address treasury_) external override onlyTimelock(_s().timelock72) {
        ControlState storage s = _s();
        emit TreasuryChanged(s.treasury, treasury_);
        s.treasury = _nonZero(treasury_);
    }

    function setFee(uint256 fee_) external override onlyTimelock(_s().timelock72) {
        ControlState storage s = _s();
        emit FeeChanged(s.fee, fee_);
        s.fee = _goodFee(fee_);
    }

    // ---------------------------------------------------------------- views

    function admin() external view override returns (address) {
        return _s().admin;
    }

    function guardian() external view override returns (address) {
        return _s().guardian;
    }

    function timelock24() external view override returns (address) {
        return _s().timelock24;
    }

    function timelock72() external view override returns (address) {
        return _s().timelock72;
    }

    function timelock7d() external view override returns (address) {
        return _s().timelock7d;
    }

    function treasury() external view override returns (address) {
        return _s().treasury;
    }

    function fee() external view override returns (uint256) {
        return _s().fee;
    }

    function pausedUntil() external view override returns (uint64) {
        return _s().pausedUntil;
    }

    function paused() external view override returns (bool) {
        return block.timestamp < _s().pausedUntil;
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

    /// @dev Nothing is fixed in this code. The name only keeps a contract of a market out.
    function fingerprint()
        public
        pure
        virtual
        override(GedhoUpgradeable, IGedhoUpgradeable)
        returns (bytes32)
    {
        return keccak256("GedhoControl");
    }

    function _timelock72() internal view override returns (address) {
        return _s().timelock72;
    }

    // ---------------------------------------------------------------- internal

    function _s() private pure returns (ControlState storage s) {
        assembly ("memory-safe") {
            s.slot := STORAGE
        }
    }

    function _nonZero(address account) private pure returns (address) {
        if (account == address(0)) revert ZeroAddress();
        return account;
    }

    function _goodFee(uint256 fee_) private pure returns (uint256) {
        if (fee_ > P.MAX_FEE) revert FeeTooHigh(P.MAX_FEE);
        return fee_;
    }
}
