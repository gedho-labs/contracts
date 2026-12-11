// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Permit.sol";

import {PackMath} from "../../src/libraries/PackMath.sol";
import {SeriesToken} from "../../src/series/SeriesToken.sol";
import {EntryChoice, EntryRequest, Series, Status} from "../../src/types/GedhoTypes.sol";

/// @notice Stands for FV: a token with permit and a price that the test sets.
contract StandInShares is ERC20Permit {
    uint256 public sharePrice = 1e18;
    Status public baseStatus;

    constructor() ERC20("Gedho Vault", "gFV") ERC20Permit("Gedho Vault") {}

    function setSharePrice(uint256 price) external {
        sharePrice = price;
    }

    function setBaseStatus(Status status) external {
        baseStatus = status;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// @notice Stands for GedhoSeries as far as the zap uses it: one series that splits and merges.
contract StandInPacks {
    IERC20 internal immutable SHARES;
    uint256 public currentSeries;
    Series internal _series;

    constructor(IERC20 shares) {
        SHARES = shares;
    }

    function open(uint256 sharesPerPack, uint64 maturity) external {
        ++currentSeries;
        bytes32 salt = bytes32(currentSeries);
        _series.fix = address(new SeriesToken{salt: salt}("Fix", "gFIX"));
        _series.yield = address(new SeriesToken{salt: salt}("Yield", "gYIELD"));
        _series.sharesPerPack = sharesPerPack;
        _series.maturity = maturity;
    }

    function seriesInfo(uint256 seriesId) external view returns (Series memory s) {
        if (seriesId == currentSeries) s = _series;
    }

    function transferAllowed(address, address) external pure returns (bool) {
        return true;
    }

    function previewSplit(uint256 packs) external view returns (uint256) {
        return PackMath.sharesFor(packs, _series.sharesPerPack);
    }

    function split(uint256 packs, address to) external returns (uint256 locked) {
        require(block.timestamp < _series.maturity, "matured");
        locked = PackMath.sharesFor(packs, _series.sharesPerPack);
        SHARES.transferFrom(msg.sender, address(this), locked);
        SeriesToken(_series.fix).mint(to, packs);
        SeriesToken(_series.yield).mint(to, packs);
    }

    function merge(uint256 packs, address to) external returns (uint256 shares) {
        SeriesToken(_series.fix).burn(msg.sender, packs);
        SeriesToken(_series.yield).burn(msg.sender, packs);
        shares = packs * _series.sharesPerPack / 1e18;
        SHARES.transfer(to, shares);
    }
}

/// @notice Stands for GedhoQueue as far as the zap uses it. It keeps what it receives, and can refuse.
contract StandInZapQueue {
    IERC20 internal immutable SHARES;
    IERC20 internal immutable USDG;
    bool public refusing;
    uint256 public requests;
    mapping(uint256 => EntryRequest) internal _entries;
    mapping(uint256 => uint256) public exitShares;
    /// @dev FV that claimEntry pays.
    mapping(uint256 => uint256) public due;

    constructor(IERC20 shares, IERC20 usdg) {
        SHARES = shares;
        USDG = usdg;
    }

    function setRefusing(bool refusing_) external {
        refusing = refusing_;
    }

    function requestEntry(uint256 usdg, uint256, address owner, EntryChoice calldata choice)
        external
        returns (uint256 id)
    {
        require(!refusing, "refused");
        USDG.transferFrom(msg.sender, address(this), usdg);
        id = ++requests;
        _entries[id].owner = owner;
        _entries[id].usdg = usdg;
        _entries[id].choice = choice;
    }

    function requestExit(uint256 shares, address owner) external returns (uint256 id) {
        require(!refusing, "refused");
        SHARES.transferFrom(msg.sender, address(this), shares);
        id = ++requests;
        _entries[id].owner = owner;
        exitShares[id] = shares;
    }

    /// @notice A final entry of `owner` that pays `shares` of FV, which the test gave this contract.
    function addFinalEntry(address owner, uint256 shares) external returns (uint256 id) {
        id = ++requests;
        _entries[id].owner = owner;
        due[id] = shares;
    }

    function entryRequest(uint256 id) external view returns (EntryRequest memory) {
        return _entries[id];
    }

    function claimEntry(uint256 id) external returns (uint256 shares, uint256, uint256) {
        shares = due[id];
        due[id] = 0;
        SHARES.transfer(_entries[id].owner, shares);
    }
}
