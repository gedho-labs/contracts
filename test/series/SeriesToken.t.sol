// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.33;

import {IERC20Errors} from "@openzeppelin/contracts/interfaces/draft-IERC6093.sol";
import {Test} from "forge-std/Test.sol";

import {ISeriesToken} from "../../src/interfaces/ISeriesToken.sol";
import {SeriesToken} from "../../src/series/SeriesToken.sol";

contract SeriesTokenTest is Test {
    SeriesToken internal token;
    address internal holder = makeAddr("gedho.holder");
    address internal stranger = makeAddr("gedho.stranger");

    /// @dev The test is the series.
    function setUp() public {
        token = new SeriesToken("ETH Gedho Fix-17DEC2026", "gFIX-ETH-17DEC2026");
    }

    function test_start() public view {
        assertEq(token.name(), "ETH Gedho Fix-17DEC2026");
        assertEq(token.symbol(), "gFIX-ETH-17DEC2026");
        assertEq(token.decimals(), 18);
        assertEq(token.totalSupply(), 0);
        assertEq(token.series(), address(this));
    }

    function test_mintAndBurn() public {
        token.mint(holder, 5e18);
        assertEq(token.balanceOf(holder), 5e18);
        token.burn(holder, 2e18);
        assertEq(token.balanceOf(holder), 3e18);
        assertEq(token.totalSupply(), 3e18);
    }

    function test_burnNeedsTheBalance() public {
        token.mint(holder, 1e18);
        vm.expectRevert(
            abi.encodeWithSelector(
                IERC20Errors.ERC20InsufficientBalance.selector, holder, 1e18, 1e18 + 1
            )
        );
        token.burn(holder, 1e18 + 1);
    }

    function testFuzz_onlyTheSeriesMintsAndBurns(address caller) public {
        vm.assume(caller != address(this));
        token.mint(caller == address(0) ? holder : caller, 1e18);
        vm.startPrank(caller);
        vm.expectRevert(ISeriesToken.NotSeries.selector);
        token.mint(caller, 1);
        vm.expectRevert(ISeriesToken.NotSeries.selector);
        token.burn(caller, 1);
        vm.stopPrank();
    }

    function test_permit() public {
        (address owner, uint256 key) = makeAddrAndKey("gedho.owner");
        bytes32 permit = keccak256(
            abi.encode(
                keccak256(
                    "Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)"
                ),
                owner,
                stranger,
                5e18,
                0,
                vm.getBlockTimestamp()
            )
        );
        bytes32 domain = keccak256(
            abi.encode(
                keccak256(
                    "EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"
                ),
                keccak256("ETH Gedho Fix-17DEC2026"),
                keccak256("1"),
                block.chainid,
                address(token)
            )
        );
        assertEq(token.DOMAIN_SEPARATOR(), domain);
        (uint8 v, bytes32 r, bytes32 s) =
            vm.sign(key, keccak256(abi.encodePacked("\x19\x01", domain, permit)));
        token.permit(owner, stranger, 5e18, vm.getBlockTimestamp(), v, r, s);
        assertEq(token.allowance(owner, stranger), 5e18);
        assertEq(token.nonces(owner), 1);
    }
}
