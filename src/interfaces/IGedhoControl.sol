// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

/// @notice Errors of the checks that every contract of a market makes with GedhoControl.
interface IGedhoAccess {
    /// @notice The caller is not Admin.
    error NotAdmin();
    /// @notice The caller is neither the guardian nor Admin.
    error NotGuardianOrAdmin();
    /// @notice The caller is not the timelock that this needs.
    error NotTimelock();
    /// @notice The guardian paused every market.
    error Paused();
}

/// @notice What every upgradeable contract of Gedho answers. Its implementation is replaced only through
/// the 72 hour timelock, by code with a higher version and the same fingerprint.
interface IGedhoUpgradeable is IGedhoAccess {
    /// @notice The new code does not have a higher version.
    error VersionNotHigher(uint256 current, uint256 next);
    /// @notice The new code was built with other values.
    error WrongFingerprint(address implementation);

    /// @notice Number of this code. An upgrade raises it.
    /// @custom:caller view
    function version() external view returns (uint256);

    /// @notice Hash of the values that this code was built with. It only catches a wrong deployment: new
    /// code can lie about it.
    /// @custom:caller view
    function fingerprint() external view returns (bytes32);
}

/// @notice Roles, pause, protocol fee and treasury, once for every market. Every market asks it.
interface IGedhoControl is IGedhoUpgradeable {
    event AdminChanged(address indexed oldAdmin, address indexed newAdmin);
    event GuardianChanged(address indexed oldGuardian, address indexed newGuardian);
    /// @notice `delay` is 24 hours, 72 hours or 7 days.
    event TimelockChanged(
        uint256 indexed delay, address indexed oldTimelock, address indexed newTimelock
    );
    event TreasuryChanged(address indexed oldTreasury, address indexed newTreasury);
    /// @notice 1e18 is 100%. It applies from the next series.
    event FeeChanged(uint256 oldFee, uint256 newFee);
    /// @notice Every market is paused until `until`.
    event PauseStarted(address indexed guardian, uint64 until);
    event PauseEnded(address indexed admin);

    /// @notice The caller is not the guardian.
    error NotGuardian();
    /// @notice The fee is above the highest one.
    error FeeTooHigh(uint256 highest);
    /// @notice The address is zero.
    error ZeroAddress();

    /// @notice The roles at the start. Every address must be set.
    struct Roles {
        address admin;
        address guardian;
        address timelock24;
        address timelock72;
        address timelock7d;
        address treasury;
    }

    /// @notice Sets the roles and the fee once, through the proxy.
    /// @custom:caller deployer
    function initialize(Roles calldata roles, uint256 fee_) external;

    // ---------------------------------------------------------------- guardian and Admin

    /// @notice Pauses every market for 14 days from now, also while a pause is running.
    /// @dev Guardian only.
    /// @custom:caller guardian
    function pause() external;

    /// @notice Ends the pause at once.
    /// @dev Admin only.
    /// @custom:caller admin
    function unpause() external;

    // ---------------------------------------------------------------- timelocks

    /// @dev 7 day timelock only. The cancellers of the other two timelocks change in the same batch.
    /// @custom:caller timelock-7d
    function setGuardian(address guardian_) external;

    /// @dev 72 hour timelock only.
    /// @custom:caller timelock-72h
    function setAdmin(address admin_) external;

    /// @dev 72 hour timelock only.
    /// @custom:caller timelock-72h
    function setTimelock24(address timelock) external;

    /// @dev 72 hour timelock only.
    /// @custom:caller timelock-72h
    function setTimelock72(address timelock) external;

    /// @dev 7 day timelock only, so that the guardian is never replaced faster than in 7 days.
    /// @custom:caller timelock-7d
    function setTimelock7d(address timelock) external;

    /// @dev 72 hour timelock only.
    /// @custom:caller timelock-72h
    function setTreasury(address treasury_) external;

    /// @dev 72 hour timelock only. At most `MAX_FEE`.
    /// @custom:caller timelock-72h
    function setFee(uint256 fee_) external;

    // ---------------------------------------------------------------- views

    /// @notice Multisig of the team.
    /// @custom:caller view
    function admin() external view returns (address);

    /// @notice Pauses, and cancels in the 24 and 72 hour timelocks.
    /// @custom:caller view
    function guardian() external view returns (address);

    /// @custom:caller view
    function timelock24() external view returns (address);

    /// @custom:caller view
    function timelock72() external view returns (address);

    /// @custom:caller view
    function timelock7d() external view returns (address);

    /// @notice Receives the protocol fee.
    /// @custom:caller view
    function treasury() external view returns (address);

    /// @notice Share of the rise of the funding index that series pay, 1e18 is 100%.
    /// @custom:caller view
    function fee() external view returns (uint256);

    /// @notice End of the pause, zero or past when there is none.
    /// @custom:caller view
    function pausedUntil() external view returns (uint64);

    /// @custom:caller view
    function paused() external view returns (bool);
}
