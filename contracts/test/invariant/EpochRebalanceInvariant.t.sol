// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.26;

import {CommonBase} from "forge-std/Base.sol";
import {StdCheats} from "forge-std/StdCheats.sol";
import {StdUtils} from "forge-std/StdUtils.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {BaseCustomAccounting} from "uniswap-hooks/base/BaseCustomAccounting.sol";

import {EpochRebalanceHook} from "src/hooks/EpochRebalanceHook.sol";
import {ForgeTest} from "../utils/ForgeTest.sol";

/**
 * @notice Drives the scheduled-weight pool through deposits, withdrawals, swaps of all four kinds, round trips and
 * the passage of time across and beyond the glide, keeping a ledger of every token that crossed into or out of it.
 */
contract EpochRebalanceHandler is CommonBase, StdCheats, StdUtils {
    EpochRebalanceHook internal immutable hook;
    PoolSwapTest internal immutable router;
    IERC20 internal immutable token0;
    IERC20 internal immutable token1;
    PoolKey internal key;
    uint256 internal immutable end;

    address[] internal actors;

    /// @notice What the pool should hold, from the flows alone.
    uint256 public ledger0;
    uint256 public ledger1;

    uint256 public swaps;
    uint256 public roundTrips;
    uint256 public warps;
    bool public ghostSwapMissedItsQuote;
    bool public ghostSwapReducedTheInvariant;
    bool public ghostRoundTripProfited;
    bool public ghostLiquidityDiluted;

    constructor(EpochRebalanceHook _hook, PoolSwapTest _router, PoolKey memory _key, uint256 _end) {
        hook = _hook;
        router = _router;
        key = _key;
        end = _end;
        token0 = IERC20(Currency.unwrap(_key.currency0));
        token1 = IERC20(Currency.unwrap(_key.currency1));
        (ledger0, ledger1) = hook.reserves();

        for (uint256 i = 0; i < 3; i++) {
            address a = address(uint160(0xE90C0 + i));
            actors.push(a);
            deal(address(token0), a, 1e24);
            deal(address(token1), a, 1e24);
            vm.startPrank(a);
            token0.approve(address(hook), type(uint256).max);
            token1.approve(address(hook), type(uint256).max);
            vm.stopPrank();
        }
        deal(address(token0), address(this), 1e26);
        deal(address(token1), address(this), 1e26);
        token0.approve(address(router), type(uint256).max);
        token1.approve(address(router), type(uint256).max);
    }

    function actorCount() external view returns (uint256) {
        return actors.length;
    }

    function actorAt(uint256 i) external view returns (address) {
        return actors[i];
    }

    function addLiquidity(uint256 who, uint256 amount0, uint256 amount1) external {
        address a = actors[who % actors.length];
        amount0 = bound(amount0, 1e9, 200e18);
        amount1 = bound(amount1, 1e9, 200e18);
        uint256 before0 = token0.balanceOf(a);
        uint256 before1 = token1.balanceOf(a);
        (uint256 r0, uint256 r1, uint256 supply) = _book();
        vm.prank(a);
        try hook.addLiquidity(
            BaseCustomAccounting.AddLiquidityParams({
                amount0Desired: amount0,
                amount1Desired: amount1,
                amount0Min: 0,
                amount1Min: 0,
                deadline: block.timestamp,
                tickLower: 0,
                tickUpper: 0,
                userInputSalt: bytes32(0)
            })
        ) {
            ledger0 += before0 - token0.balanceOf(a);
            ledger1 += before1 - token1.balanceOf(a);
            _checkNotDiluted(r0, r1, supply);
        } catch {}
    }

    function removeLiquidity(uint256 who, uint256 fractionBps) external {
        address a = actors[who % actors.length];
        uint256 shares = (hook.balanceOf(a) * bound(fractionBps, 1, 10_000)) / 10_000;
        if (shares == 0) return;
        uint256 before0 = token0.balanceOf(a);
        uint256 before1 = token1.balanceOf(a);
        (uint256 r0, uint256 r1, uint256 supply) = _book();
        vm.prank(a);
        try hook.removeLiquidity(
            BaseCustomAccounting.RemoveLiquidityParams({
                liquidity: shares,
                amount0Min: 0,
                amount1Min: 0,
                deadline: block.timestamp,
                tickLower: 0,
                tickUpper: 0,
                userInputSalt: bytes32(0)
            })
        ) {
            ledger0 -= token0.balanceOf(a) - before0;
            ledger1 -= token1.balanceOf(a) - before1;
            _checkNotDiluted(r0, r1, supply);
        } catch {}
    }

    function swap(bool zeroForOne, bool exactInput, uint256 amount) external {
        (uint256 r0, uint256 r1) = hook.reserves();
        // Up to most of the side being bought, so swaps reach deep into the curve.
        uint256 cap = ((zeroForOne ? r1 : r0) * 9) / 10;
        if (cap < 1e6) return;
        amount = bound(amount, 1e6, cap);
        uint256 quoted;
        try hook.quote(zeroForOne, exactInput, amount) returns (uint256 q) {
            quoted = q;
        } catch {
            return;
        }
        uint256 invariantBefore = hook.invariant();
        (bool ok, uint256 paid, uint256 got) = _swap(zeroForOne, exactInput, amount);
        if (!ok) return;
        swaps++;
        if (exactInput ? (paid != amount || got != quoted) : (got != amount || paid != quoted)) {
            ghostSwapMissedItsQuote = true;
        }
        // Same block, so the same weight: the curve may only gain from a trade.
        if (hook.invariant() < invariantBefore) ghostSwapReducedTheInvariant = true;
    }

    /// @notice Swap one way and swap straight back for the same amount of the first input, within one block.
    function roundTrip(bool zeroForOne, uint256 amount) external {
        (uint256 r0, uint256 r1) = hook.reserves();
        uint256 cap = ((zeroForOne ? r0 : r1) * 3) / 10;
        if (cap < 1e6) return;
        amount = bound(amount, 1e6, cap);
        (IERC20 tin, IERC20 tout) = zeroForOne ? (token0, token1) : (token1, token0);
        uint256 snapIn = tin.balanceOf(address(this));
        uint256 snapOut = tout.balanceOf(address(this));
        (bool ok,,) = _swap(zeroForOne, true, amount);
        if (!ok) return;
        (ok,,) = _swap(!zeroForOne, false, amount);
        if (!ok) return;
        roundTrips++;
        // The input currency is back where it started; the trader can only have spent some of the other one.
        if (tin.balanceOf(address(this)) != snapIn || tout.balanceOf(address(this)) > snapOut) {
            ghostRoundTripProfited = true;
        }
    }

    /// @notice Let time pass, sometimes a little and sometimes past the end of the schedule.
    function warp(uint256 seconds_) external {
        seconds_ = bound(seconds_, 1, 20 days);
        if (block.timestamp > end + 30 days) return;
        vm.warp(block.timestamp + seconds_);
        warps++;
    }

    function _book() internal view returns (uint256 r0, uint256 r1, uint256 supply) {
        (r0, r1) = hook.reserves();
        supply = hook.totalSupply();
    }

    /// @dev A deposit or withdrawal must round in the pool's favour, so neither reserve per share may fall across one.
    function _checkNotDiluted(uint256 r0, uint256 r1, uint256 supply) internal {
        (uint256 n0, uint256 n1, uint256 nSupply) = _book();
        if (n0 * supply < r0 * nSupply || n1 * supply < r1 * nSupply) ghostLiquidityDiluted = true;
    }

    function _swap(bool zeroForOne, bool exactInput, uint256 amount)
        internal
        returns (bool ok, uint256 paid, uint256 got)
    {
        (IERC20 tin, IERC20 tout) = zeroForOne ? (token0, token1) : (token1, token0);
        uint256 beforeIn = tin.balanceOf(address(this));
        uint256 beforeOut = tout.balanceOf(address(this));
        try router.swap(
            key,
            SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: exactInput ? -int256(amount) : int256(amount),
                sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        ) {
            ok = true;
        } catch {
            return (false, 0, 0);
        }
        paid = beforeIn - tin.balanceOf(address(this));
        got = tout.balanceOf(address(this)) - beforeOut;
        if (zeroForOne) {
            ledger0 += paid;
            ledger1 -= got;
        } else {
            ledger1 += paid;
            ledger0 -= got;
        }
    }
}

/**
 * @title EpochRebalanceInvariantTest
 * @notice Stateful invariants for the scheduled-weight index pool: reserves are exactly the sum of the flows and are
 * never emptied, every swap settles at its quote and never lowers the curve's invariant at the weight in force, no
 * round trip pays the trader, deposits and withdrawals never dilute the providers who stay, the weight never leaves
 * its schedule, and every provider can always withdraw.
 */
contract EpochRebalanceInvariantTest is ForgeTest {
    EpochRebalanceHook internal hook;
    EpochRebalanceHandler internal handler;
    PoolKey internal poolKey;

    uint160 internal constant FLAGS = uint160(
        Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG
            | Hooks.BEFORE_SWAP_FLAG | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG
    );

    uint64 internal t0;
    uint64 internal tEnd;

    function setUp() public {
        setUpForge();
        vm.warp(1_800_000_000);
        // A four-point glide that rises and then falls, so the interpolation runs in both directions.
        t0 = uint64(block.timestamp + 5 days);
        tEnd = uint64(block.timestamp + 120 days);
        EpochRebalanceHook.Checkpoint[] memory schedule = new EpochRebalanceHook.Checkpoint[](4);
        schedule[0] = EpochRebalanceHook.Checkpoint({time: t0, weight0Bps: 2_500});
        schedule[1] = EpochRebalanceHook.Checkpoint({time: t0 + 30 days, weight0Bps: 8_500});
        schedule[2] = EpochRebalanceHook.Checkpoint({time: t0 + 60 days, weight0Bps: 6_000});
        schedule[3] = EpochRebalanceHook.Checkpoint({time: tEnd, weight0Bps: 1_500});

        hook = EpochRebalanceHook(
            deployHookTo(
                "src/hooks/EpochRebalanceHook.sol:EpochRebalanceHook",
                FLAGS,
                abi.encode(address(manager), schedule, uint256(45), "Index LP", "IDX-LP")
            )
        );
        poolKey = PoolKey(currency0, currency1, 0, 60, IHooks(address(hook)));
        manager.initialize(poolKey, SQRT_PRICE_1_1);

        IERC20(Currency.unwrap(currency0)).approve(address(hook), type(uint256).max);
        IERC20(Currency.unwrap(currency1)).approve(address(hook), type(uint256).max);
        hook.addLiquidity(
            BaseCustomAccounting.AddLiquidityParams({
                amount0Desired: 100e18,
                amount1Desired: 300e18,
                amount0Min: 0,
                amount1Min: 0,
                deadline: block.timestamp,
                tickLower: 0,
                tickUpper: 0,
                userInputSalt: bytes32(0)
            })
        );

        handler = new EpochRebalanceHandler(hook, swapRouter, poolKey, tEnd);
        targetContract(address(handler));
    }

    /// @dev The pool's claims are exactly what flowed in minus what flowed out.
    function invariant_reservesEqualTheFlows() public view {
        (uint256 r0, uint256 r1) = hook.reserves();
        assertEq(r0, handler.ledger0(), "reserve0 drifted from the flows");
        assertEq(r1, handler.ledger1(), "reserve1 drifted from the flows");
    }

    /// @dev The PoolManager holds the tokens behind the hook's claims.
    function invariant_claimsAreBacked() public view {
        (uint256 r0, uint256 r1) = hook.reserves();
        assertGe(IERC20(Currency.unwrap(currency0)).balanceOf(address(manager)), r0, "currency0 claims unbacked");
        assertGe(IERC20(Currency.unwrap(currency1)).balanceOf(address(manager)), r1, "currency1 claims unbacked");
    }

    /// @dev No sequence of swaps empties either side: a weighted curve never sells its last unit.
    function invariant_neitherReserveIsEverEmptied() public view {
        (uint256 r0, uint256 r1) = hook.reserves();
        assertGt(r0, 0, "currency0 emptied");
        assertGt(r1, 0, "currency1 emptied");
    }

    function invariant_everySwapSettlesAtItsQuote() public view {
        assertFalse(handler.ghostSwapMissedItsQuote(), "a swap settled away from its quote");
    }

    function invariant_noSwapLowersTheInvariantAtTheWeightInForce() public view {
        assertFalse(handler.ghostSwapReducedTheInvariant(), "a swap reduced the curve's invariant");
    }

    function invariant_noRoundTripPaysTheTrader() public view {
        assertFalse(handler.ghostRoundTripProfited(), "a round trip returned more than it cost");
    }

    function invariant_liquidityChangesNeverDilute() public view {
        assertFalse(handler.ghostLiquidityDiluted(), "a deposit or withdrawal diluted the other providers");
    }

    /// @dev The weight in force is always inside the schedule's band, whatever the time.
    function invariant_theWeightNeverLeavesItsSchedule() public view {
        uint256 w = hook.currentWeightBps();
        assertGe(w, 1_500, "below the lowest checkpoint");
        assertLe(w, 8_500, "above the highest checkpoint");
        if (block.timestamp <= t0) assertEq(w, 2_500, "flat before the first checkpoint");
        if (block.timestamp >= tEnd) assertEq(w, 1_500, "flat after the last checkpoint");
    }

    function invariant_sharesAddUp() public view {
        uint256 sum = hook.balanceOf(address(hook)) + hook.balanceOf(address(this));
        for (uint256 i = 0; i < handler.actorCount(); i++) {
            sum += hook.balanceOf(handler.actorAt(i));
        }
        assertEq(sum, hook.totalSupply(), "shares outside the known holders");
    }

    /// @dev Every provider can redeem every share, in turn, and the redemptions never exceed the reserves.
    function invariant_everyProviderCanLeave() public {
        uint256 snap = vm.snapshotState();
        (uint256 r0, uint256 r1) = hook.reserves();
        uint256 out0;
        uint256 out1;
        for (uint256 i = 0; i <= handler.actorCount(); i++) {
            address a = i == handler.actorCount() ? address(this) : handler.actorAt(i);
            uint256 shares = hook.balanceOf(a);
            if (shares == 0) continue;
            (uint256 q0, uint256 q1) = hook.reserves();
            uint256 supply = hook.totalSupply();
            if ((shares * q0) / supply == 0 && (shares * q1) / supply == 0) continue; // dust, refused by design
            uint256 b0 = IERC20(Currency.unwrap(currency0)).balanceOf(a);
            uint256 b1 = IERC20(Currency.unwrap(currency1)).balanceOf(a);
            vm.prank(a);
            hook.removeLiquidity(
                BaseCustomAccounting.RemoveLiquidityParams({
                    liquidity: shares,
                    amount0Min: 0,
                    amount1Min: 0,
                    deadline: block.timestamp,
                    tickLower: 0,
                    tickUpper: 0,
                    userInputSalt: bytes32(0)
                })
            );
            out0 += IERC20(Currency.unwrap(currency0)).balanceOf(a) - b0;
            out1 += IERC20(Currency.unwrap(currency1)).balanceOf(a) - b1;
        }
        assertLe(out0, r0, "paid out more currency0 than held");
        assertLe(out1, r1, "paid out more currency1 than held");
        assertEq(hook.totalSupply(), 1_000 + _dust(), "shares left beyond the locked minimum and dust");
        vm.revertToState(snap);
    }

    /// @dev Shares too small to redeem stay behind; count them so the exit check is exact.
    function _dust() private view returns (uint256 left) {
        for (uint256 i = 0; i <= handler.actorCount(); i++) {
            address a = i == handler.actorCount() ? address(this) : handler.actorAt(i);
            left += hook.balanceOf(a);
        }
    }

    function afterInvariant() public view {
        assertGt(handler.swaps(), 0, "no swap ever filled");
        assertGt(handler.roundTrips(), 0, "no round trip ever completed");
        assertGt(handler.warps(), 0, "time never moved");
    }
}
