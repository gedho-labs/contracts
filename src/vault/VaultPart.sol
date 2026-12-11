// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {GedhoParameters as P} from "../config/GedhoParameters.sol";
import {IGedhoQueue} from "../interfaces/IGedhoQueue.sol";
import {ISwapRouter02, IUniswapV3Pool} from "../interfaces/IUniswapV3.sol";
import {WithdrawalPurpose, WithdrawalTicket} from "../types/GedhoTypes.sol";
import {VaultStatus} from "./VaultStatus.sol";

/// @notice What every contract of the code of the vault besides the vault itself shares. The vault runs
/// them with delegatecall, on its own data and money. They hold nothing, and their own storage is never
/// used.
/// @custom:oz-upgrades-unsafe-allow state-variable-immutable
abstract contract VaultPart is VaultStatus {
    using SafeERC20 for IERC20;

    /// @dev The only address at which this code runs. Computed before the vault is deployed.
    address private immutable VAULT;

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor(address vault) {
        VAULT = vault;
    }

    /// @dev On every function: a direct call, or a delegatecall from another contract, fails.
    modifier onlyVault() {
        _onlyVault();
        _;
    }

    function _onlyVault() private view {
        if (address(this) != VAULT) revert NotVault();
    }

    /// @dev The vault compares it with its own before it uses this code. Only the vault answers it
    /// otherwise.
    function fingerprint() external view onlyVault returns (bytes32) {
        return _fingerprint();
    }

    // ---------------------------------------------------------------- token
    // The vault answers these itself. Here they would only show the empty storage of this contract.
    // DOMAIN_SEPARATOR cannot be overridden; it only names this address, for which permit fails.

    function name() public view override onlyVault returns (string memory) {
        return super.name();
    }

    function symbol() public view override onlyVault returns (string memory) {
        return super.symbol();
    }

    function decimals() public view override onlyVault returns (uint8) {
        return super.decimals();
    }

    function totalSupply() public view override onlyVault returns (uint256) {
        return super.totalSupply();
    }

    function balanceOf(address account) public view override onlyVault returns (uint256) {
        return super.balanceOf(account);
    }

    function allowance(address owner, address spender)
        public
        view
        override
        onlyVault
        returns (uint256)
    {
        return super.allowance(owner, spender);
    }

    function transfer(address to, uint256 value) public override onlyVault returns (bool) {
        return super.transfer(to, value);
    }

    function approve(address spender, uint256 value) public override onlyVault returns (bool) {
        return super.approve(spender, value);
    }

    function transferFrom(address from, address to, uint256 value)
        public
        override
        onlyVault
        returns (bool)
    {
        return super.transferFrom(from, to, value);
    }

    function permit(
        address owner,
        address spender,
        uint256 value,
        uint256 deadline,
        uint8 v,
        bytes32 r,
        bytes32 s
    ) public override onlyVault {
        super.permit(owner, spender, value, deadline, v, r, s);
    }

    function nonces(address owner) public view override onlyVault returns (uint256) {
        return super.nonces(owner);
    }

    function eip712Domain()
        public
        view
        override
        onlyVault
        returns (bytes1, string memory, string memory, uint256, address, bytes32, uint256[] memory)
    {
        return super.eip712Domain();
    }

    // ---------------------------------------------------------------- shared by the other code

    /// @dev Worst price of an order of the contract above a Chainlink price that is still fresh.
    function _worstOrderPrice(uint256 chainlink) internal view returns (uint256) {
        return Math.ceilDiv(chainlink * (ONE + CONTRACT_ORDER_TOLERANCE_BPS), ONE);
    }

    /// @dev For orders that must go out even when Chainlink is old: twice its last price then.
    function _closingPrice() internal view returns (uint256) {
        (uint256 fresh,) = _freshPrice();
        if (fresh != 0) return _worstOrderPrice(fresh);
        return _lastPrice() * P.OLD_PRICE_MULTIPLE;
    }

    /// @dev The least USDG for an amount of the asset at the worst price that a trade accepts.
    function _leastForSale(uint256 asset, uint256 price) internal view returns (uint256) {
        return Math.mulDiv(
            asset, price * (ONE - SWAP_TOLERANCE_BPS), VALUE_SCALE * ONE, Math.Rounding.Ceil
        );
    }

    /// @dev Exact input in the pool of the market through SwapRouter02, to the vault. Counts what moved.
    /// A refusal of the router reaches the caller as it came.
    function _swap(bool sells, uint256 amountIn, uint256 least)
        internal
        returns (uint256 spent, uint256 received)
    {
        bool ok;
        bytes memory failure;
        (ok, failure, spent, received) = _exchange(sells, amountIn, least);
        if (!ok) {
            assembly ("memory-safe") {
                revert(add(failure, 0x20), mload(failure))
            }
        }
    }

    /// @dev The same, for a caller that goes on when the router refuses: nothing moved then.
    function _trySwap(bool sells, uint256 amountIn, uint256 least)
        internal
        returns (bool ok, uint256 spent, uint256 received)
    {
        (ok,, spent, received) = _exchange(sells, amountIn, least);
    }

    function _exchange(bool sells, uint256 amountIn, uint256 least)
        private
        returns (bool ok, bytes memory failure, uint256 spent, uint256 received)
    {
        (IERC20 tokenIn, IERC20 tokenOut) = sells ? (ASSET, USDG) : (USDG, ASSET);
        uint256 inBefore = tokenIn.balanceOf(address(this));
        uint256 outBefore = tokenOut.balanceOf(address(this));
        tokenIn.forceApprove(SWAP_ROUTER, amountIn);
        (ok, failure) = SWAP_ROUTER.call(
            abi.encodeCall(
                ISwapRouter02.exactInputSingle,
                (ISwapRouter02.ExactInputSingleParams({
                        tokenIn: address(tokenIn),
                        tokenOut: address(tokenOut),
                        fee: IUniswapV3Pool(POOL).fee(),
                        recipient: address(this),
                        amountIn: amountIn,
                        amountOutMinimum: least,
                        sqrtPriceLimitX96: 0
                    }))
            )
        );
        if (!ok) {
            tokenIn.forceApprove(SWAP_ROUTER, 0);
            return (false, failure, 0, 0);
        }
        spent = inBefore - tokenIn.balanceOf(address(this));
        received = tokenOut.balanceOf(address(this)) - outBefore;
        if (spent < amountIn) tokenIn.forceApprove(SWAP_ROUTER, 0);
        if (received < least) revert PriceTooLow(received, least);
    }

    /// @dev The receiver is always the queue.
    function _payQueue(uint256 total, uint256[] memory filled, uint256[] memory parts) internal {
        USDG.safeTransfer(QUEUE, total);
        for (uint256 i; i < filled.length; ++i) {
            WithdrawalTicket storage t = _state().ticket[filled[i]];
            bool exit = t.purpose == WithdrawalPurpose.ExitPayout;
            IGedhoQueue(QUEUE).fundRound(uint64(t.ref), exit ? parts[i] : 0, exit ? 0 : parts[i]);
        }
    }
}
