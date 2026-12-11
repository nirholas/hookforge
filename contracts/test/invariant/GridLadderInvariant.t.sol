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

import {GridLadderHook} from "src/hooks/GridLadderHook.sol";
import {ForgeTest} from "../utils/ForgeTest.sol";

/**
 * @notice Drives the ladder pool through random liquidity changes and swaps of all four kinds (sell or buy currency0,
 * exact input or exact output), round trips, and buying the pool out of currency0 entirely, and keeps a ledger of
 * every token that crossed into or out of it.
 */
contract GridLadderHandler is CommonBase, StdCheats, StdUtils {
    GridLadderHook internal immutable hook;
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
    uint256 public soldOut;
    bool public ghostSwapMissedItsQuote;
    bool public ghostRoundTripProfited;
    bool public ghostLiquidityDiluted;

    constructor(GridLadderHook _hook, PoolSwapTest _router, PoolKey memory _key) {
        hook = _hook;
        router = _router;
        key = _key;
        token0 = IERC20(Currency.unwrap(_key.currency0));
        token1 = IERC20(Currency.unwrap(_key.currency1));
        (ledger0, ledger1) = hook.reserves();

        for (uint256 i = 0; i < 3; i++) {
            address a = address(uint160(0xA11CE0 + i));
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
        amount0 = bound(amount0, 1e12, 100e18);
        amount1 = bound(amount1, 1e12, 200e18);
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
        amount = bound(amount, 1e12, 30e18);
        uint256 quoted;
        try hook.quote(zeroForOne, exactInput, amount) returns (uint256 q) {
            quoted = q;
        } catch {
            return;
        }
        (bool ok, uint256 paid, uint256 got) = _swap(zeroForOne, exactInput, amount);
        if (!ok) return;
        swaps++;
        // Exact input pays `amount` and receives the quote; exact output receives `amount` and pays the quote.
        if (exactInput ? (paid != amount || got != quoted) : (got != amount || paid != quoted)) {
            ghostSwapMissedItsQuote = true;
        }
    }

    /// @notice Buy every unit of currency0 the pool holds, the trade that leaves one side empty.
    function sellOut() external {
        (uint256 r0,) = hook.reserves();
        if (r0 == 0) return;
        (bool ok,,) = _swap(false, false, r0);
        if (ok) soldOut++;
    }

    /// @notice Sell or buy some currency0 and immediately reverse it for the same currency0 amount.
    function roundTrip(bool sellFirst, uint256 amount) external {
        amount = bound(amount, 1e12, 20e18);
        uint256 snap0 = token0.balanceOf(address(this));
        uint256 snap1 = token1.balanceOf(address(this));
        (bool ok,,) = sellFirst ? _swap(true, true, amount) : _swap(false, false, amount);
        if (!ok) return;
        (ok,,) = sellFirst ? _swap(false, false, amount) : _swap(true, true, amount);
        if (!ok) return;
        roundTrips++;
        // currency0 is back where it started; the trader may only have lost currency1.
        if (token0.balanceOf(address(this)) != snap0 || token1.balanceOf(address(this)) > snap1) {
            ghostRoundTripProfited = true;
        }
    }

    function _book() internal view returns (uint256 r0, uint256 r1, uint256 supply) {
        (r0, r1) = hook.reserves();
        supply = hook.totalSupply();
    }

    /// @dev A deposit or withdrawal rounds in the pool's favour, so neither reserve per share may fall across one.
    function _checkNotDiluted(uint256 r0, uint256 r1, uint256 supply) internal {
        (uint256 n0, uint256 n1, uint256 nSupply) = _book();
        if (n0 * supply < r0 * nSupply || n1 * supply < r1 * nSupply) ghostLiquidityDiluted = true;
    }

    /// @return ok Whether the swap went through.
    /// @return paid What the trader gave up, in the input currency.
    /// @return got What the trader received, in the output currency.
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
 * @title GridLadderInvariantTest
 * @notice Stateful invariants for the two-ladder pool: its reserves are exactly the sum of the flows, every swap
 * settles at its quote, no round trip from any reachable inventory pays the trader, no deposit or withdrawal
 * dilutes the providers who stay, the book stays uncrossed and
 * inside its bounds, and every liquidity provider can always leave.
 */
contract GridLadderInvariantTest is ForgeTest {
    GridLadderHook internal hook;
    GridLadderHandler internal handler;
    PoolKey internal poolKey;

    uint256 internal constant Q96 = 1 << 96;
    uint160 internal constant FLAGS = uint160(
        Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG
            | Hooks.BEFORE_SWAP_FLAG | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG
    );

    function setUp() public {
        setUpForge();
        // Bid and ask on different band widths and steps, so the walks cross band edges at different inventories.
        GridLadderHook.Ladder memory bid = GridLadderHook.Ladder({
            baseX96: (Q96 * 9_900) / 10_000, stepX96: Q96 / 1_000, floorX96: Q96 / 2, bandSize: 1e18
        });
        GridLadderHook.Ladder memory ask = GridLadderHook.Ladder({
            baseX96: (Q96 * 10_100) / 10_000, stepX96: Q96 / 650, floorX96: (Q96 * 55) / 100, bandSize: 1.5e18
        });
        hook = GridLadderHook(
            deployHookTo(
                "src/hooks/GridLadderHook.sol:GridLadderHook",
                FLAGS,
                abi.encode(address(manager), bid, ask, "Grid LP", "GRID-LP")
            )
        );
        poolKey = PoolKey(currency0, currency1, 0, 60, IHooks(address(hook)));
        manager.initialize(poolKey, SQRT_PRICE_1_1);

        IERC20(Currency.unwrap(currency0)).approve(address(hook), type(uint256).max);
        IERC20(Currency.unwrap(currency1)).approve(address(hook), type(uint256).max);
        hook.addLiquidity(
            BaseCustomAccounting.AddLiquidityParams({
                amount0Desired: 50e18,
                amount1Desired: 100e18,
                amount0Min: 0,
                amount1Min: 0,
                deadline: block.timestamp,
                tickLower: 0,
                tickUpper: 0,
                userInputSalt: bytes32(0)
            })
        );

        handler = new GridLadderHandler(hook, swapRouter, poolKey);
        targetContract(address(handler));
    }

    /// @dev The pool's claims are exactly what flowed in minus what flowed out. Nothing appears or leaks.
    function invariant_reservesEqualTheFlows() public view {
        (uint256 r0, uint256 r1) = hook.reserves();
        assertEq(r0, handler.ledger0(), "reserve0 drifted from the flows");
        assertEq(r1, handler.ledger1(), "reserve1 drifted from the flows");
    }

    /// @dev Joining or leaving never takes value from the providers who stay: reserves per share only hold or grow.
    function invariant_liquidityChangesNeverDilute() public view {
        assertFalse(handler.ghostLiquidityDiluted(), "a deposit or withdrawal diluted the other providers");
    }

    /// @dev The PoolManager actually holds the tokens behind the hook's claims.
    function invariant_claimsAreBacked() public view {
        (uint256 r0, uint256 r1) = hook.reserves();
        assertGe(IERC20(Currency.unwrap(currency0)).balanceOf(address(manager)), r0, "currency0 claims unbacked");
        assertGe(IERC20(Currency.unwrap(currency1)).balanceOf(address(manager)), r1, "currency1 claims unbacked");
    }

    /// @dev Every swap that went through moved exactly the quoted amounts.
    function invariant_everySwapSettlesAtItsQuote() public view {
        assertFalse(handler.ghostSwapMissedItsQuote(), "a swap settled away from its quote");
    }

    /// @dev From whatever inventory the pool has reached, a trader who reverses a trade never comes out ahead.
    function invariant_noRoundTripPaysTheTrader() public view {
        assertFalse(handler.ghostRoundTripProfited(), "a round trip returned more than it cost");
    }

    /// @dev At the current inventory the ask is never below the bid, and both stay between their floor and base.
    function invariant_theBookIsUncrossedAndBounded() public view {
        uint256 bidPrice = hook.currentBidX96();
        uint256 askPrice = hook.currentAskX96();
        assertGe(askPrice, bidPrice, "the book crossed");
        (uint256 bidBase,, uint256 bidFloor,) = hook.bid();
        (uint256 askBase,, uint256 askFloor,) = hook.ask();
        assertLe(bidPrice, bidBase, "bid above its base");
        assertGe(bidPrice, bidFloor, "bid below its floor");
        assertLe(askPrice, askBase, "ask above its base");
        assertGe(askPrice, askFloor, "ask below its floor");
    }

    /// @dev Shares are held only by the seed provider, the handler's actors and the locked minimum.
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
        vm.revertToState(snap);
    }

    function afterInvariant() public view {
        assertGt(handler.swaps(), 0, "no swap ever filled");
        assertGt(handler.roundTrips(), 0, "no round trip ever completed");
        assertGt(handler.soldOut(), 0, "the pool never sold out of currency0");
    }
}
