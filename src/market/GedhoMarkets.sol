// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IGedhoControl} from "../interfaces/IGedhoControl.sol";
import {IGedhoMarket} from "../interfaces/IGedhoMarket.sol";
import {IGedhoMarkets} from "../interfaces/IGedhoMarkets.sol";
import {IGedhoVault} from "../interfaces/IGedhoVault.sol";
import {IGedhoZap} from "../interfaces/IGedhoZap.sol";

/// @notice The list of markets. Admin adds a set of contracts or marks one closed. It holds no money
/// and cannot call a vault.
contract GedhoMarkets is IGedhoMarkets {
    IGedhoControl public immutable control;

    struct Record {
        Set set;
        bool closed;
    }

    uint256 private _count;
    uint256 private _active;
    mapping(uint256 id => Record) private _record;
    mapping(bytes32 label => uint256 id) private _idOfLabel;
    mapping(address vault => uint256 id) private _idOfVault;

    constructor(IGedhoControl control_) {
        if (address(control_) == address(0)) revert BadSet();
        control = control_;
    }

    modifier onlyAdmin() {
        if (msg.sender != control.admin()) revert NotAdmin();
        _;
    }

    function add(Set calldata set) external override onlyAdmin returns (uint256 id) {
        _checkSet(set);
        if (_idOfVault[set.vault] != 0) revert AlreadyListed(set.vault);
        string memory label = IGedhoMarket(set.market).label();
        bytes32 key = keccak256(bytes(label));
        if (_idOfLabel[key] != 0) revert LabelTaken(label);
        id = ++_count;
        _record[id] = Record({set: set, closed: false});
        _idOfLabel[key] = id;
        _idOfVault[set.vault] = id;
        ++_active;
        emit MarketAdded(id, label, set.vault, set.zap);
    }

    function close(uint256 id) external override onlyAdmin {
        Record storage r = _record[id];
        if (r.set.vault == address(0)) revert UnknownMarket(id);
        if (r.closed) revert AlreadyClosed(id);
        r.closed = true;
        string memory label = IGedhoMarket(r.set.market).label();
        delete _idOfLabel[keccak256(bytes(label))];
        --_active;
        emit MarketClosed(id, label, r.set.vault);
    }

    function count() external view override returns (uint256) {
        return _count;
    }

    function get(uint256 id) external view override returns (Set memory set, bool closed) {
        Record storage r = _require(id);
        return (r.set, r.closed);
    }

    function labelOf(uint256 id) external view override returns (string memory) {
        return IGedhoMarket(_require(id).set.market).label();
    }

    function idOf(string calldata label) external view override returns (uint256) {
        return _idOfLabel[keccak256(bytes(label))];
    }

    function idOfVault(address vault) external view override returns (uint256) {
        return _idOfVault[vault];
    }

    function activeCount() external view override returns (uint256) {
        return _active;
    }

    function activeAt(uint256 i) external view override returns (uint256 id) {
        uint256 seen;
        uint256 n = _count;
        for (uint256 k = 1; k <= n; ++k) {
            if (_record[k].closed) continue;
            if (seen == i) return k;
            ++seen;
        }
        revert UnknownMarket(0);
    }

    function sharePool(uint256 id) external view override returns (address) {
        return IGedhoZap(_require(id).set.zap).sharePool();
    }

    function _require(uint256 id) private view returns (Record storage r) {
        r = _record[id];
        if (r.set.vault == address(0)) revert UnknownMarket(id);
    }

    function _checkSet(Set calldata set) private view {
        if (
            set.market == address(0) || set.vault == address(0) || set.queue == address(0)
                || set.series == address(0) || set.oracle == address(0) || set.codec == address(0)
                || set.zap == address(0)
        ) revert BadSet();
        IGedhoVault vault = IGedhoVault(set.vault);
        if (address(vault.market()) != set.market || vault.codec() != set.codec) revert BadSet();
        if (
            vault.queue() != set.queue || vault.series() != set.series
                || vault.oracle() != set.oracle
        ) {
            revert BadSet();
        }
        if (IGedhoZap(set.zap).vault() != set.vault) revert BadSet();
    }
}
