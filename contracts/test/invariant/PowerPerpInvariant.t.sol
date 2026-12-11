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

import {PowerPerpHook} from "src/hooks/PowerPerpHook.sol";
import {ForgeTest} from "../utils/ForgeTest.sol";

/**
 * @notice Drives a heavily weighted pool through deposits, withdrawals, swaps of all four kinds (dust included) and
 * same-block round trips, keeping a ledger of every token that crossed into or out of it.
 */
contract PowerPerpHandler is CommonBase, StdCheats, StdUtils {
    PowerPerpHook internal immutable hook;
    PoolSwapTest internal immutable router;
    IERC20 internal immutable token0;
    IERC20 internal immutable token1;
    PoolKey internal key;

    address[] internal actors;

    /// @notice What the pool should hold, from the flows alone.
    uint256 public ledger0;
    uint256 public ledger1;

    uint256 public swaps;
    uint256 public roundTrips;
    bool public ghostSwapMissedItsQuote;
    bool public ghostSwapReducedTheInvariant;
    bool public ghostPriceMovedWithTheTrader;
    bool public ghostRoundTripProfited;
    bool public ghostLiquidityDiluted;
    bool public ghostLiquidityMovedThePrice;

    constructor(PowerPerpHook _hook, PoolSwapTest _router, PoolKey memory _key) {
        hook = _hook;
        router = _router;
        key = _key;
        token0 = IERC20(Currency.unwrap(_key.currency0));
        token1 = IERC20(Currency.unwrap(_key.currency1));
        (ledger0, ledger1) = hook.reserves();

        for (uint256 i = 0; i < 3; i++) {
            address a = address(uint160(0x9E90 + i));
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
        amount0 = bound(amount0, 1e9, 400e18);
        amount1 = bound(amount1, 1e9, 400e18);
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
            _checkLiquidityChange(r0, r1, supply);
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
            _checkLiquidityChange(r0, r1, supply);
        } catch {}
    }

    /// @notice Any of the four swap kinds, from a single wei up to most of the side being bought.
    function swap(bool zeroForOne, bool exactInput, uint256 amount) external {
        (uint256 r0, uint256 r1) = hook.reserves();
        uint256 cap = ((zeroForOne ? r1 : r0) * 9) / 10;
        if (cap == 0) return;
        amount = bound(amount, 1, cap);
        uint256 quoted;
        try hook.quote(zeroForOne, exactInput, amount) returns (uint256 q) {
            quoted = q;
        } catch {
            return;
        }
        uint256 invariantBefore = hook.invariant();
        uint256 priceBefore = hook.spotPrice();
        (bool ok, uint256 paid, uint256 got) = _swap(zeroForOne, exactInput, amount);
        if (!ok) return;
        swaps++;
        if (exactInput ? (paid != amount || got != quoted) : (got != amount || paid != quoted)) {
            ghostSwapMissedItsQuote = true;
        }
        if (hook.invariant() < invariantBefore) ghostSwapReducedTheInvariant = true;
        // Selling currency0 can only cheapen it, and buying it can only make it dearer.
        uint256 priceAfter = hook.spotPrice();
        if (zeroForOne ? priceAfter > priceBefore : priceAfter < priceBefore) ghostPriceMovedWithTheTrader = true;
    }

    /// @notice Swap one way and swap straight back for the same amount of the first input, within one block.
    function roundTrip(bool zeroForOne, uint256 amount) external {
        (uint256 r0, uint256 r1) = hook.reserves();
        uint256 cap = ((zeroForOne ? r0 : r1) * 3) / 10;
        if (cap == 0) return;
        amount = bound(amount, 1, cap);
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

    function _book() internal view returns (uint256 r0, uint256 r1, uint256 supply) {
        (r0, r1) = hook.reserves();
        supply = hook.totalSupply();
    }

    /// @dev A deposit or withdrawal must round in the pool's favour, so neither reserve per share may fall across one.
    /// It also joins or leaves in proportion: with each side moved by `shares * r / supply` plus a rounding error
    /// under one wei, `n1 * r0 - r1 * n0` is `e1 * r0 - e0 * r1`, which is under `r0 + r1`. Anything past that moved
    /// the pool's price.
    function _checkLiquidityChange(uint256 r0, uint256 r1, uint256 supply) internal {
        (uint256 n0, uint256 n1, uint256 nSupply) = _book();
        if (n0 * supply < r0 * nSupply || n1 * supply < r1 * nSupply) ghostLiquidityDiluted = true;
        uint256 lhs = n1 * r0;
        uint256 rhs = r1 * n0;
        if ((lhs > rhs ? lhs - rhs : rhs - lhs) >= r0 + r1) ghostLiquidityMovedThePrice = true;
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
 * @title PowerPerpInvariantTest
 * @notice Stateful invariants for the weighted pool at an 85/15 weight: reserves are exactly the sum of the flows and
 * are never emptied, every swap settles at its quote, never lowers `x^w * y^(1-w)` and moves the price against the
 * trader, no round trip pays, deposits and withdrawals never dilute the providers who stay or move the price, and
 * every provider can always withdraw.
 */
contract PowerPerpInvariantTest is ForgeTest {
    PowerPerpHook internal hook;
    PowerPerpHandler internal handler;
    PoolKey internal poolKey;

    uint160 internal constant FLAGS = uint160(
        Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG
            | Hooks.BEFORE_SWAP_FLAG | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG
    );

    function setUp() public {
        setUpForge();
        // A heavy weight, so the swap exponent is far from one (85/15 is 5.67 one way and 0.18 the other).
        hook = PowerPerpHook(
            deployHookTo(
                "src/hooks/PowerPerpHook.sol:PowerPerpHook",
                FLAGS,
                abi.encode(address(manager), uint256(8_500), uint256(30), "Heavy LP", "HVY-LP")
            )
        );
        poolKey = PoolKey(currency0, currency1, 0, 60, IHooks(address(hook)));
        manager.initialize(poolKey, SQRT_PRICE_1_1);

        IERC20(Currency.unwrap(currency0)).approve(address(hook), type(uint256).max);
        IERC20(Currency.unwrap(currency1)).approve(address(hook), type(uint256).max);
        hook.addLiquidity(
            BaseCustomAccounting.AddLiquidityParams({
                amount0Desired: 300e18,
                amount1Desired: 40e18,
                amount0Min: 0,
                amount1Min: 0,
                deadline: block.timestamp,
                tickLower: 0,
                tickUpper: 0,
                userInputSalt: bytes32(0)
            })
        );

        handler = new PowerPerpHandler(hook, swapRouter, poolKey);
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

    function invariant_noSwapLowersTheInvariant() public view {
        assertFalse(handler.ghostSwapReducedTheInvariant(), "a swap reduced x^w * y^(1-w)");
    }

    function invariant_everySwapMovesThePriceAgainstTheTrader() public view {
        assertFalse(handler.ghostPriceMovedWithTheTrader(), "a swap moved the price in the trader's favour");
    }

    function invariant_noRoundTripPaysTheTrader() public view {
        assertFalse(handler.ghostRoundTripProfited(), "a round trip returned more than it cost");
    }

    function invariant_liquidityChangesNeverDilute() public view {
        assertFalse(handler.ghostLiquidityDiluted(), "a deposit or withdrawal diluted the other providers");
    }

    function invariant_liquidityChangesNeverMoveThePrice() public view {
        assertFalse(handler.ghostLiquidityMovedThePrice(), "a deposit or withdrawal moved the pool's price");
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
    }
}
