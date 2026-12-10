// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Pool} from "@uniswap/v4-core/src/libraries/Pool.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {StreamDCAHook} from "src/hooks/StreamDCAHook.sol";
import {ForgeTest} from "../utils/ForgeTest.sol";

/// @notice Opens, closes and settles many streams in both directions on one pool, with outside
///         traders moving the price and time passing between calls. Sizes range up to more than the
///         in-range liquidity can absorb, so batches fill partially as well as fully.
contract StreamDCAHandler is Test {
    StreamDCAHook internal immutable hook;
    IPoolManager internal immutable manager;
    PoolSwapTest internal immutable router;
    IERC20 internal immutable token0;
    IERC20 internal immutable token1;
    PoolKey internal key;
    PoolId internal immutable id;

    address[3] internal owners = [address(0xA1), address(0xA2), address(0xA3)];

    /// @dev Budget each stream was opened with, to check nothing ever spends past it.
    mapping(uint256 => uint256) public budgetOf;
    /// @dev Set if a close paid out anything other than what the stream recorded.
    bool public misPaid;
    string public misPaidReason;
    /// @dev Set if settlement ever reverted, which would freeze every swap on the pool.
    bool public stuck;
    /// @dev Set if a trade failed although its price limit was still ahead of the price when it was sent.
    bool public traderReverted;

    constructor(StreamDCAHook hook_, IPoolManager manager_, PoolSwapTest router_, PoolKey memory key_) {
        hook = hook_;
        manager = manager_;
        router = router_;
        key = key_;
        id = key_.toId();
        token0 = IERC20(Currency.unwrap(key_.currency0));
        token1 = IERC20(Currency.unwrap(key_.currency1));

        for (uint256 i; i < 3; i++) {
            deal(address(token0), owners[i], 1e30);
            deal(address(token1), owners[i], 1e30);
            vm.startPrank(owners[i]);
            token0.approve(address(hook), type(uint256).max);
            token1.approve(address(hook), type(uint256).max);
            vm.stopPrank();
        }
        deal(address(token0), address(this), 1e30);
        deal(address(token1), address(this), 1e30);
        token0.approve(address(router), type(uint256).max);
        token1.approve(address(router), type(uint256).max);
    }

    function open(uint256 who, bool zeroForOne, uint256 budget, uint256 target, uint256 periodLength, uint256 periods)
        external
    {
        budget = bound(budget, 1e6, 300e18);
        target = bound(target, 1, 80e18);
        periodLength = bound(periodLength, 1 hours, 3 days);
        periods = bound(periods, 1, 30);
        vm.prank(owners[who % 3]);
        uint256 stream =
            hook.open(key, zeroForOne, uint128(budget), uint128(target), uint64(periodLength), uint32(periods));
        budgetOf[stream] = budget;
    }

    function close(uint256 seed) external {
        uint256 count = hook.streamCount(id);
        if (count == 0) return;
        uint256 stream = bound(seed, 0, count - 1);
        (address owner, bool zeroForOne, uint128 remaining, uint128 acquired,,,,,) = hook.streamOf(id, stream);
        if (owner == address(0)) return;
        IERC20 spend = zeroForOne ? token0 : token1;
        IERC20 acquire = zeroForOne ? token1 : token0;
        uint256 spendBefore = spend.balanceOf(owner);
        uint256 acquireBefore = acquire.balanceOf(owner);

        vm.prank(owner);
        try hook.close(key, stream) {
            if (spend.balanceOf(owner) - spendBefore != remaining) _flag("close refunded the wrong budget");
            if (acquire.balanceOf(owner) - acquireBefore != acquired) _flag("close paid out the wrong proceeds");
        } catch {
            // The only legitimate refusal is a stream with nothing in it.
            if (remaining != 0 || acquired != 0) _flag("a funded stream could not close");
        }
    }

    function poke() external {
        try hook.poke(key) {}
        catch {
            stuck = true;
        }
    }

    function trade(bool zeroForOne, uint256 amount) external {
        _trade(zeroForOne, amount, zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1);
    }

    /// @dev A trader with a price limit of their own, anywhere between the current price and the end of the range.
    function tradeWithLimit(bool zeroForOne, uint256 amount, uint256 limitSeed) external {
        (uint160 price,,,) = StateLibrary.getSlot0(manager, id);
        uint256 lo = zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : uint256(price) + 1;
        uint256 hi = zeroForOne ? uint256(price) - 1 : TickMath.MAX_SQRT_PRICE - 1;
        if (lo > hi) return;
        _trade(zeroForOne, amount, uint160(bound(limitSeed, lo, hi)));
    }

    /// @dev A trade whose limit the price had not reached before it was sent must go through. The only refusal
    ///      allowed is the PoolManager's own, for a limit the price already sat at before any stream settled.
    function _trade(bool zeroForOne, uint256 amount, uint160 limit) internal {
        amount = bound(amount, 1e12, 60e18);
        (uint160 before,,,) = StateLibrary.getSlot0(manager, id);
        bool alreadyAtLimit = zeroForOne ? before <= limit : before >= limit;
        try router.swap(
            key,
            SwapParams({zeroForOne: zeroForOne, amountSpecified: -int256(amount), sqrtPriceLimitX96: limit}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        ) {}
        catch (bytes memory reason) {
            if (!alreadyAtLimit || bytes4(reason) != Pool.PriceLimitAlreadyExceeded.selector) {
                stuck = true;
                traderReverted = !alreadyAtLimit;
            }
        }
    }

    function passTime(uint256 secs) external {
        skip(bound(secs, 1 minutes, 4 days));
    }

    function _flag(string memory reason) internal {
        misPaid = true;
        misPaidReason = reason;
    }
}

contract StreamDCAHookInvariantTest is ForgeTest {
    StreamDCAHook internal hook;
    StreamDCAHandler internal handler;
    PoolKey internal poolKey;
    PoolId internal poolId;

    function setUp() public {
        setUpForge();
        vm.warp(1_000_000);
        hook = StreamDCAHook(
            deployHookTo(
                "src/hooks/StreamDCAHook.sol:StreamDCAHook",
                uint160(Hooks.BEFORE_SWAP_FLAG),
                abi.encode(address(manager))
            )
        );
        poolKey = PoolKey(currency0, currency1, 3000, 60, IHooks(address(hook)));
        poolId = poolKey.toId();
        manager.initialize(poolKey, SQRT_PRICE_1_1);
        // Concentrated liquidity, so a large enough batch runs out of range and fills partially.
        modifyLiquidityRouter.modifyLiquidity(
            poolKey, ModifyLiquidityParams(-24000, 24000, 5e19, bytes32(0)), ZERO_BYTES
        );

        handler = new StreamDCAHandler(hook, manager, swapRouter, poolKey);
        targetContract(address(handler));
    }

    function _totals() internal view returns (uint256 owed0, uint256 owed1, uint256 bought1, uint256 bought0) {
        uint256 count = hook.streamCount(poolId);
        for (uint256 i; i < count; i++) {
            (address owner, bool zeroForOne, uint128 remaining, uint128 acquired,,,,,) = hook.streamOf(poolId, i);
            if (owner == address(0)) continue;
            if (zeroForOne) {
                owed0 += remaining;
                bought1 += acquired;
            } else {
                owed1 += remaining;
                bought0 += acquired;
            }
        }
    }

    /// @notice The hook always holds at least the unspent budget of every open stream, in each
    ///         currency, so every stream can be refunded in full whatever order they close in.
    function invariant_unspentBudgetsAreAlwaysHeld() public view {
        (uint256 owed0, uint256 owed1,,) = _totals();
        assertGe(IERC20(Currency.unwrap(currency0)).balanceOf(address(hook)), owed0, "currency0 budgets underfunded");
        assertGe(IERC20(Currency.unwrap(currency1)).balanceOf(address(hook)), owed1, "currency1 budgets underfunded");
    }

    /// @notice Everything streams have bought is backed by the hook's claims on the PoolManager.
    function invariant_everythingBoughtIsBacked() public view {
        (,, uint256 bought1, uint256 bought0) = _totals();
        assertGe(manager.balanceOf(address(hook), currency1.toId()), bought1, "currency1 proceeds unbacked");
        assertGe(manager.balanceOf(address(hook), currency0.toId()), bought0, "currency0 proceeds unbacked");
    }

    /// @notice No stream spends past its budget or settles past its schedule.
    function invariant_noStreamOverspendsOrOverruns() public view {
        uint256 count = hook.streamCount(poolId);
        for (uint256 i; i < count; i++) {
            (address owner,, uint128 remaining,,,,, uint32 periodsDone, uint32 periods) = hook.streamOf(poolId, i);
            if (owner == address(0)) continue;
            assertLe(remaining, handler.budgetOf(i), "remaining budget grew");
            assertLe(periodsDone, periods, "settled past the final period");
        }
    }

    /// @notice Every close paid out exactly what its stream recorded, and no funded stream was ever
    ///         refused.
    function invariant_closesPayExactlyWhatWasRecorded() public view {
        assertFalse(handler.misPaid(), handler.misPaidReason());
    }

    /// @notice Settlement never reverts, so it can never freeze the pool's swaps or a keeper's poke, even
    ///         after a batch drains the liquidity in range and pins the price at its limit.
    function invariant_settlementNeverFreezesThePool() public view {
        assertFalse(handler.stuck(), "a poke or an ordinary trade reverted");
    }

    /// @notice Settling streams inside a trader's swap never makes that swap revert: whatever the trader's price
    ///         limit, settlement stops short of it, so a trade that could go through before settlement still does.
    function invariant_settlementNeverRevertsATradersSwap() public view {
        assertFalse(handler.traderReverted(), "stream settlement made a trader's swap revert");
    }
}
