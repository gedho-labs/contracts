// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";

import {IZkLighter} from "../../src/interfaces/IZkLighter.sol";

/// @notice Lighter with several markets. The functions of IZkLighter behave as on chain: they only queue.
/// The test decides when Lighter processes the queue, what fills, and what happens to the position.
/// @dev A size times a price is USDG with 6 decimals, such as 4 and 2 decimals for ETH. An account trades
/// one market and keeps `cash`, its value without the part that moves with the price: value = cash +
/// position * mark. Functions without a market are for ETH.
contract MockLighter is IZkLighter {
    using SafeCast for uint256;
    uint8 internal constant DEPOSIT = 61;
    uint8 internal constant CHANGE_PUB_KEY = 62;
    uint8 internal constant CANCEL_ALL_ORDERS = 65;
    uint8 internal constant WITHDRAW = 66;
    uint8 internal constant CREATE_ORDER = 67;

    uint48 internal constant NIL_ACCOUNT = type(uint48).max;
    uint16 internal constant USDG_ASSET = 3;
    uint16 internal constant ETH_MARKET = 0;
    uint16 internal constant NIL_MARKET = 255;
    uint8 internal constant PERPS = 0;
    uint256 internal constant MIN_DEPOSIT = 1e6;
    uint64 internal constant MAX_WITHDRAWAL = 2 ** 60;
    uint256 internal constant MAX_ORDER_QUOTE = type(uint48).max;
    uint64 internal constant KEY_MODULUS = 0xffffffff00000001;
    uint256 internal constant MIN_RESTING_SIZE = 50;
    uint256 internal constant MIN_RESTING_QUOTE = 10e6;
    uint256 internal constant DEFAULT_INITIAL_BPS = 5000;

    uint256 public constant PRIORITY_EXPIRATION = 14 days;

    struct Account {
        address owner;
        uint48 master;
        int256 cash;
        /// @dev Money of the other route. It is no collateral.
        uint256 spot;
        /// @dev Negative is short.
        int256 position;
        uint256 initialBps;
        uint16 market;
        /// @dev Withdrawals that were executed and cannot be collected yet.
        uint256 inTransit;
        uint256 liquidatedSize;
        uint256 liquidatedNotional;
        bool exited;
    }

    struct Market {
        uint32 mark;
        /// @dev Price at which orders fill.
        uint32 book;
        /// @dev Size that can still fill. The largest value means no limit.
        uint256 liquidity;
        uint256 maintenanceBps;
        mapping(uint256 hour => bool) fundingSettled;
    }

    /// @dev Order of an API key that waits in the order book.
    struct Resting {
        bool isAsk;
        uint256 size;
        uint32 price;
    }

    struct Request {
        uint8 kind;
        uint48 account;
        uint48 master;
        uint64 expiration;
        uint64 amount;
        uint16 market;
        uint32 price;
        uint8 slot;
        uint8 route;
        bool isAsk;
        bytes key;
        bytes32 pubDataHash;
    }

    struct Result {
        bool processed;
        /// @dev Lighter took the request. An order can be taken and still fill nothing.
        bool accepted;
        uint256 size;
        uint256 notional;
    }

    event RequestProcessed(uint64 indexed serialId, bool accepted, uint256 size, uint256 notional);

    error ZkLighter_DesertModeActive();
    error ZkLighter_DesertError();

    error ZkLighter_InvalidWithdrawAmount();
    /// @dev Any parameter that does not fit. Checked before the account of the sender.
    error AdditionalZkLighter_Error();
    error AdditionalZkLighter_AccountIsNotRegistered();
    error AdditionalZkLighter_InvalidAccountIndex();
    error AdditionalZkLighter_InvalidAssetIndex();
    error AdditionalZkLighter_InvalidDepositAmount();

    IERC20 public immutable USDG;

    bool public desertMode;
    uint64 public executedPriorityRequestCount;
    uint64 public openPriorityRequestCount;
    mapping(address owner => uint48) public addressToAccountIndex;

    mapping(address owner => uint256) public depositsCredited;
    mapping(address owner => uint256) public withdrawalsExecuted;

    uint48 private _lastMaster = 999;
    uint48 private _lastSubaccount = NIL_ACCOUNT - 1;
    uint48[] private _all;
    mapping(uint48 index => Account) private _accounts;
    mapping(uint48 master => uint48[]) private _accountsOf;
    mapping(uint48 master => uint128) private _pending;
    mapping(uint48 index => mapping(uint8 slot => bytes)) private _keys;
    mapping(uint48 index => Resting[]) private _resting;
    uint8 private _signerSlot;
    bytes private _signer;
    mapping(uint64 serialId => Request) private _requests;
    mapping(uint64 serialId => Result) private _results;
    mapping(uint48 index => mapping(uint256 hour => int256)) private _funding;
    mapping(uint16 market => Market) private _markets;

    /// @dev Perps or spot. Anything else is no value of the type, refused before anything else.
    modifier knownRoute(uint8 route) {
        if (route > 1) {
            assembly {
                revert(0, 0)
            }
        }
        _;
    }

    modifier onlyActive() {
        if (desertMode) revert ZkLighter_DesertModeActive();
        _;
    }

    /// @dev Until the test chooses a key, everything is signed.
    modifier signed(uint48 index) {
        require(!desertMode, "stopped");
        require(
            _signer.length == 0 || keccak256(_keys[index][_signerSlot]) == keccak256(_signer), "key"
        );
        _;
    }

    modifier running() {
        require(!desertMode, "stopped");
        _;
    }

    constructor(IERC20 usdg) {
        USDG = usdg;
        addMarket(ETH_MARKET, 120);
    }

    // ---------------------------------------------------------------- on chain

    function deposit(address to, uint16 assetIndex, uint8 routeType, uint256 amount)
        external
        payable
        knownRoute(routeType)
        onlyActive
    {
        if (assetIndex != USDG_ASSET) revert AdditionalZkLighter_InvalidAssetIndex();
        if (msg.value != 0 || amount < MIN_DEPOSIT) {
            revert AdditionalZkLighter_InvalidDepositAmount();
        }
        if (to == address(0)) revert AdditionalZkLighter_AccountIsNotRegistered();
        USDG.transferFrom(msg.sender, address(this), amount);

        uint48 index = addressToAccountIndex[to];
        if (index == 0) {
            index = ++_lastMaster;
            addressToAccountIndex[to] = index;
            _open(index, index, to);
        }
        Request memory request;
        request.kind = DEPOSIT;
        request.account = index;
        request.master = index;
        request.amount = amount.toUint64();
        request.route = routeType;
        _queue(request, abi.encodePacked(DEPOSIT, index, to, assetIndex, routeType, uint64(amount)));
        emit Deposit(index, to, assetIndex, routeType, uint128(amount));
    }

    function changePubKey(uint48 accountIndex, uint8 apiKeyIndex, bytes calldata pubKey)
        external
        onlyActive
    {
        if (apiKeyIndex > 254) revert AdditionalZkLighter_Error();
        _checkKey(pubKey);
        uint48 master = _master();
        Request memory request;
        request.kind = CHANGE_PUB_KEY;
        request.account = accountIndex == NIL_ACCOUNT ? master : accountIndex;
        request.master = master;
        request.slot = apiKeyIndex;
        request.key = pubKey;
        _queue(
            request, abi.encodePacked(CHANGE_PUB_KEY, request.account, master, apiKeyIndex, pubKey)
        );
    }

    function createOrder(
        uint48 accountIndex,
        uint16 marketIndex,
        uint48 baseAmount,
        uint32 price,
        uint8 isAsk,
        uint8 orderType
    ) external onlyActive {
        _checkAccount(accountIndex);
        if (isAsk > 1 || orderType > 1 || price == 0 || marketIndex == NIL_MARKET) {
            revert AdditionalZkLighter_Error();
        }
        uint48 master = _master();
        Request memory request;
        request.kind = CREATE_ORDER;
        request.account = accountIndex;
        request.master = master;
        request.market = marketIndex;
        request.amount = baseAmount;
        request.price = price;
        request.isAsk = isAsk == 1;
        _queue(
            request,
            abi.encodePacked(
                CREATE_ORDER,
                accountIndex,
                master,
                uint64(marketIndex),
                baseAmount,
                price,
                isAsk,
                orderType
            )
        );
    }

    function cancelAllOrders(uint48 accountIndex) external onlyActive {
        _checkAccount(accountIndex);
        uint48 master = _master();
        Request memory request;
        request.kind = CANCEL_ALL_ORDERS;
        request.account = accountIndex;
        request.master = master;
        _queue(request, abi.encodePacked(CANCEL_ALL_ORDERS, accountIndex, master));
    }

    function withdraw(uint48 accountIndex, uint16 assetIndex, uint8 routeType, uint64 baseAmount)
        external
        knownRoute(routeType)
        onlyActive
    {
        _checkAccount(accountIndex);
        if (assetIndex != USDG_ASSET) revert AdditionalZkLighter_InvalidAssetIndex();
        if (baseAmount == 0 || baseAmount >= MAX_WITHDRAWAL) revert AdditionalZkLighter_Error();
        uint48 master = _master();
        Request memory request;
        request.kind = WITHDRAW;
        request.account = accountIndex;
        request.master = master;
        request.amount = baseAmount;
        request.route = routeType;
        _queue(
            request,
            abi.encodePacked(WITHDRAW, accountIndex, master, assetIndex, routeType, baseAmount)
        );
    }

    function withdrawPendingBalance(address owner, uint16 assetIndex, uint128 baseAmount) external {
        uint48 master = addressToAccountIndex[owner];
        if (assetIndex != USDG_ASSET || baseAmount == 0 || baseAmount > _pending[master]) {
            revert ZkLighter_InvalidWithdrawAmount();
        }
        _pending[master] -= baseAmount;
        USDG.transfer(owner, baseAmount);
        emit WithdrawPending(owner, assetIndex, baseAmount);
    }

    function activateDesertMode() external returns (bool) {
        if (openPriorityRequestCount == 0) return false;
        if (block.timestamp < _requests[executedPriorityRequestCount].expiration) return false;
        if (!desertMode) {
            desertMode = true;
            emit DesertMode();
        }
        return true;
    }

    /// @dev In place of a proof, the amount must be what the account is worth.
    function performDesert(
        uint48 accountIndex,
        address l1Address,
        uint16 assetIndex,
        uint128 totalBaseAmount,
        bytes calldata
    ) external {
        Account storage a = _accounts[accountIndex];
        if (!desertMode || a.exited) revert ZkLighter_DesertError();
        uint48 master = addressToAccountIndex[l1Address];

        if (
            master == 0 || assetIndex != USDG_ASSET || a.master != master
                || totalBaseAmount != exitValue(accountIndex)
        ) revert ZkLighter_DesertError();
        a.exited = true;
        _pending[master] += totalBaseAmount;
    }

    function cancelOutstandingDepositsForDesertMode(uint64 n, bytes[] calldata priorityPubData)
        external
    {
        if (!desertMode || n == 0 || n > openPriorityRequestCount || n != priorityPubData.length) {
            revert ZkLighter_DesertError();
        }
        for (uint64 i; i < n; ++i) {
            Request storage request = _requests[executedPriorityRequestCount + i];
            if (keccak256(priorityPubData[i]) != request.pubDataHash) {
                revert ZkLighter_DesertError();
            }
            if (request.kind == DEPOSIT) _pending[request.account] += request.amount;
        }
        executedPriorityRequestCount += n;
        openPriorityRequestCount -= n;
    }

    function getPendingBalance(address owner, uint16 assetIndex) external view returns (uint128) {
        return assetIndex == USDG_ASSET ? _pending[addressToAccountIndex[owner]] : 0;
    }

    // ---------------------------------------------------------------- inside Lighter: the queue

    /// @notice Lighter processes the oldest requests.
    function process(uint64 n) public {
        require(!desertMode, "stopped");
        for (; n > 0; --n) {
            uint64 id = executedPriorityRequestCount;
            Result memory r = _execute(_requests[id]);
            r.processed = true;
            _results[id] = r;
            ++executedPriorityRequestCount;
            --openPriorityRequestCount;
            emit RequestProcessed(id, r.accepted, r.size, r.notional);
        }
    }

    function processAll() external {
        process(openPriorityRequestCount);
    }

    /// @notice Executed withdrawals of the accounts of `owner` can be collected.
    function finishWithdrawals(address owner) external {
        require(!desertMode, "stopped");
        uint48 master = addressToAccountIndex[owner];
        uint48[] storage list = _accountsOf[master];
        for (uint256 i; i < list.length; ++i) {
            Account storage a = _accounts[list[i]];
            _pending[master] += uint128(a.inTransit);
            a.inTransit = 0;
        }
    }

    // ---------------------------------------------------------------- inside Lighter: the market

    function addMarket(uint16 market, uint256 maintenanceBps) public {
        _markets[market].liquidity = type(uint256).max;
        _markets[market].maintenanceBps = maintenanceBps;
    }

    /// @notice From now on the account trades this market.
    function useMarket(uint48 index, uint16 market) external {
        require(_accounts[index].position == 0, "position");
        _accounts[index].market = market;
    }

    /// @notice Sets the mark and the price at which orders fill. The mark stays where it was when
    /// Lighter stopped.
    function setPrice(uint16 market, uint32 price) public {
        if (!desertMode) _markets[market].mark = price;
        _markets[market].book = price;
    }

    function setPrice(uint32 price) external {
        setPrice(ETH_MARKET, price);
    }

    function setBookPrice(uint16 market, uint32 price) public {
        _markets[market].book = price;
    }

    function setBookPrice(uint32 price) external {
        setBookPrice(ETH_MARKET, price);
    }

    /// @notice Zero makes orders fail, a small size fills them in part.
    function setLiquidity(uint16 market, uint256 size) public {
        _markets[market].liquidity = size;
    }

    function setLiquidity(uint256 size) external {
        setLiquidity(ETH_MARKET, size);
    }

    /// @notice Funding of this hour, USDG for 10,000 units of a size with 8 decimals, such as 1 ETH.
    /// Positive means longs pay.
    function settleFunding(uint16 market, int256 rate) public {
        require(!desertMode, "stopped");
        uint256 hour = block.timestamp / 1 hours * 1 hours;
        require(!_markets[market].fundingSettled[hour], "funding settled");
        _markets[market].fundingSettled[hour] = true;
        for (uint256 i; i < _all.length; ++i) {
            Account storage a = _accounts[_all[i]];
            if (a.market != market) continue;
            int256 amount = -a.position * rate / 1e6;
            a.cash += amount;
            _funding[_all[i]][hour] = amount;
        }
    }

    function settleFunding(int256 rate) external {
        settleFunding(ETH_MARKET, rate);
    }

    /// @notice Lighter takes over a short that is below the maintenance margin.
    function liquidate(uint48 index, uint256 size, uint32 price) external {
        require(liquidatable(index), "enough margin");
        _forceClose(index, size, price);
    }

    /// @notice Lighter reduces a short to pay for the loss of somebody else.
    function deleverage(uint48 index, uint256 size, uint32 price) external {
        _forceClose(index, size, price);
    }

    /// @notice An account loses money without a trade.
    function takeCash(uint48 index, uint256 amount) external {
        _accounts[index].cash -= amount.toInt256();
    }

    // ---------------------------------------------------------------- inside Lighter: API keys

    /// @notice From now on commands are signed with this key.
    function signWith(uint8 slot, bytes calldata key) external {
        (_signerSlot, _signer) = (slot, key);
    }

    /// @notice Order sent with the API key. It can also grow the position.
    function trade(uint48 index, bool isAsk, uint256 size, uint32 limit)
        external
        signed(index)
        returns (uint256 filled, uint256 notional)
    {
        return _trade(index, isAsk, size, limit);
    }

    function _trade(uint48 index, bool isAsk, uint256 size, uint32 limit)
        private
        returns (uint256 filled, uint256 notional)
    {
        require(!desertMode, "stopped");
        Account storage a = _accounts[index];
        filled = _fillable(a.market, size, isAsk, limit);
        int256 worth = _worthAfter(a, filled, isAsk);
        int256 position = a.position + _signed(filled, isAsk);
        bool grows = _abs(position) > _abs(a.position)
            || (position != 0 && (position > 0) != (a.position > 0));
        uint256 needed =
            grows ? _abs(position) * _markets[a.market].mark * a.initialBps / 10_000 : 0;
        if (worth < int256(needed)) return (0, 0);
        notional = _fill(a, filled, isAsk);
    }

    /// @notice Order that waits. Only these have a minimum.
    function placeOrder(uint48 index, bool isAsk, uint256 size, uint32 price)
        external
        signed(index)
    {
        require(size >= MIN_RESTING_SIZE && size * price >= MIN_RESTING_QUOTE, "minimum");
        _resting[index].push(Resting(isAsk, size, price));
    }

    /// @notice Somebody takes the order that waits longest, as far as there is liquidity.
    function takeOrder(uint48 index) external running returns (uint256 filled, uint256 notional) {
        Resting[] storage orders = _resting[index];
        Resting memory order = orders[0];
        Market storage m = _markets[_accounts[index].market];
        uint32 book = m.book;
        m.book = order.price;
        (filled, notional) = _trade(index, order.isAsk, order.size, order.price);
        m.book = book;
        orders[0].size -= filled;
        if (filled < order.size) return (filled, notional);
        for (uint256 i = 1; i < orders.length; ++i) {
            orders[i - 1] = orders[i];
        }
        orders.pop();
    }

    function restingOrders(uint48 index) external view returns (uint256) {
        return _resting[index].length;
    }

    function setInitialMargin(uint48 index, uint256 bps) external signed(index) {
        Account storage a = _accounts[index];
        require(bps >= _markets[a.market].maintenanceBps && bps <= 10_000, "margin");
        a.initialBps = bps;
    }

    /// @notice Withdrawal sent with the API key. It goes to the owner like any other.
    function withdrawWithKey(uint48 index, uint256 amount) external signed(index) returns (bool) {
        require(!desertMode, "stopped");
        return amount >= 1e6 && _withdraw(index, amount, PERPS);
    }

    function createSubaccount(address owner) external running returns (uint48 index) {
        uint48 master = addressToAccountIndex[owner];
        require(master != 0, "no account");
        index = _lastSubaccount--;
        _open(index, master, owner);
    }

    function moveBetween(uint48 from, uint48 to, uint256 amount) external signed(from) {
        require(_accounts[from].master == _accounts[to].master, "other owner");
        require(amount.toInt256() <= freeCollateral(from), "margin");
        _accounts[from].cash -= int256(amount);
        _accounts[to].cash += int256(amount);
    }

    /// @notice Money from another Lighter account. `msg.sender` pays for it.
    function gift(uint48 index, uint256 amount) external running {
        USDG.transferFrom(msg.sender, address(this), amount);
        _accounts[index].cash += amount.toInt256();
        depositsCredited[_accounts[index].owner] += amount;
    }

    // ---------------------------------------------------------------- views

    function markPrice() external view returns (uint32) {
        return _markets[ETH_MARKET].mark;
    }

    function bookPrice() external view returns (uint32) {
        return _markets[ETH_MARKET].book;
    }

    function account(uint48 index) external view returns (Account memory) {
        return _accounts[index];
    }

    function accountsOf(address owner) external view returns (uint48[] memory) {
        return _accountsOf[addressToAccountIndex[owner]];
    }

    function apiKey(uint48 index, uint8 slot) external view returns (bytes memory) {
        return _keys[index][slot];
    }

    function fundingAt(uint48 index, uint256 hour) external view returns (int256) {
        return _funding[index][hour];
    }

    function result(uint64 serialId) external view returns (Result memory) {
        return _results[serialId];
    }

    function value(uint48 index) public view returns (int256) {
        Account storage a = _accounts[index];
        return a.cash + a.position * int256(uint256(_markets[a.market].mark));
    }

    /// @notice Most that can be withdrawn. Negative when the account is below its initial margin.
    function freeCollateral(uint48 index) public view returns (int256) {
        Account storage a = _accounts[index];
        return
            value(index)
                - int256(_abs(a.position) * _markets[a.market].mark * a.initialBps / 10_000);
    }

    function liquidatable(uint48 index) public view returns (bool) {
        uint256 size = _abs(_accounts[index].position);
        Market storage m = _markets[_accounts[index].market];
        return size > 0 && value(index) < int256(size * m.mark * m.maintenanceBps / 10_000);
    }

    /// @notice What the owner gets for an account after Lighter stopped.
    function exitValue(uint48 index) public view returns (uint256) {
        int256 worth = value(index);
        return (worth > 0 ? uint256(worth) : 0) + _accounts[index].inTransit + _accounts[index].spot;
    }

    // ---------------------------------------------------------------- private

    function _open(uint48 index, uint48 master, address owner) private {
        _accounts[index].owner = owner;
        _accounts[index].master = master;
        _accounts[index].initialBps = DEFAULT_INITIAL_BPS;
        _accountsOf[master].push(index);
        _all.push(index);
    }

    function _queue(Request memory request, bytes memory pubData) private {
        uint64 id = executedPriorityRequestCount + openPriorityRequestCount;
        request.expiration = uint64(block.timestamp + PRIORITY_EXPIRATION);
        request.pubDataHash = keccak256(pubData);
        _requests[id] = request;
        ++openPriorityRequestCount;
        emit NewPriorityRequest(msg.sender, id, request.kind, pubData, request.expiration);
    }

    function _execute(Request storage request) private returns (Result memory r) {
        Account storage a = _accounts[request.account];
        // Only an account of the sender. Anything else is ignored without a failure on chain.
        if (a.master != request.master) return r;
        if (request.kind == DEPOSIT) {
            if (request.route == PERPS) a.cash += int256(uint256(request.amount));
            else a.spot += request.amount;
            depositsCredited[a.owner] += request.amount;
            r.accepted = true;
        } else if (request.kind == CHANGE_PUB_KEY) {
            _keys[request.account][request.slot] = request.key;
            r.accepted = true;
        } else if (request.kind == CANCEL_ALL_ORDERS) {
            delete _resting[request.account];
            r.accepted = true;
        } else if (request.kind == WITHDRAW) {
            r.accepted = _withdraw(request.account, request.amount, request.route);
        } else {
            (r.accepted, r.size, r.notional) = _order(a, request);
        }
    }

    /// @dev Reduce-only and immediate-or-cancel. Size zero is the whole position, cut to what the
    /// market takes in one order. A given size above that is refused.
    function _order(Account storage a, Request storage request)
        private
        returns (bool accepted, uint256 size, uint256 notional)
    {
        uint256 open = _abs(a.position);
        if (request.market != a.market) return (false, 0, 0);
        if (open == 0 || (a.position > 0) != request.isAsk) return (false, 0, 0);
        uint256 most = MAX_ORDER_QUOTE / request.price;
        size = request.amount;
        if (size == 0) size = open < most ? open : most;
        else if (size > most) return (false, 0, 0);
        if (size > open) size = open;
        size = _fillable(a.market, size, request.isAsk, request.price);
        if (_worthAfter(a, size, request.isAsk) < 0) size = 0;
        notional = _fill(a, size, request.isAsk);
        accepted = true;
    }

    function _withdraw(uint48 index, uint256 amount, uint8 route) private returns (bool) {
        Account storage a = _accounts[index];
        if (route == PERPS) {
            if (amount.toInt256() > freeCollateral(index)) return false;
            a.cash -= int256(amount);
        } else {
            if (amount > a.spot) return false;
            a.spot -= amount;
        }
        a.inTransit += amount;
        withdrawalsExecuted[a.owner] += amount;
        return true;
    }

    function _fillable(uint16 market, uint256 size, bool isAsk, uint32 limit)
        private
        view
        returns (uint256)
    {
        Market storage m = _markets[market];
        if (isAsk ? m.book < limit : m.book > limit) return 0;
        return size < m.liquidity ? size : m.liquidity;
    }

    /// @dev Value of an account after a fill. Lighter does not let an order take it below zero.
    function _worthAfter(Account storage a, uint256 size, bool isAsk)
        private
        view
        returns (int256)
    {
        int256 change = _signed(size, isAsk);
        Market storage m = _markets[a.market];
        return
            a.cash - change * int256(uint256(m.book)) + (a.position + change)
                * int256(uint256(m.mark));
    }

    function _signed(uint256 size, bool isAsk) private pure returns (int256) {
        return isAsk ? -int256(size) : int256(size);
    }

    function _fill(Account storage a, uint256 size, bool isAsk) private returns (uint256 notional) {
        Market storage m = _markets[a.market];
        notional = size * m.book;
        if (m.liquidity != type(uint256).max) m.liquidity -= size;
        a.position += isAsk ? -int256(size) : int256(size);
        a.cash += isAsk ? int256(notional) : -int256(notional);
    }

    /// @dev Never worse than the price at which the account is worth nothing.
    function _forceClose(uint48 index, uint256 size, uint32 price) private {
        require(!desertMode, "stopped");
        Account storage a = _accounts[index];
        uint256 open = _abs(a.position);
        require(a.position < 0 && size > 0 && size <= open, "no such short");
        uint256 notional = size * price;
        uint256 most = a.cash > 0 ? uint256(a.cash) * size / open : 0;
        if (notional > most) notional = most;
        a.position += int256(size);
        a.cash -= int256(notional);
        a.liquidatedSize += size;
        a.liquidatedNotional += notional;
    }

    function _checkAccount(uint48 index) private pure {
        if (index == NIL_ACCOUNT) revert AdditionalZkLighter_InvalidAccountIndex();
    }

    function _master() private view returns (uint48 master) {
        master = addressToAccountIndex[msg.sender];
        if (master == 0) revert AdditionalZkLighter_AccountIsNotRegistered();
    }

    /// @dev Five little-endian numbers below the modulus, not all zero.
    function _checkKey(bytes calldata key) private pure {
        if (key.length != 40) revert AdditionalZkLighter_Error();
        bool zero = true;
        for (uint256 i; i < 40; i += 8) {
            uint64 limb;
            for (uint256 j; j < 8; ++j) {
                limb |= uint64(uint8(key[i + j])) << uint64(8 * j);
            }
            if (limb >= KEY_MODULUS) revert AdditionalZkLighter_Error();
            if (limb != 0) zero = false;
        }
        if (zero) revert AdditionalZkLighter_Error();
    }

    function _abs(int256 x) private pure returns (uint256) {
        return uint256(x < 0 ? -x : x);
    }
}
