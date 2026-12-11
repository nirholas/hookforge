// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {BaseCustomAccounting} from "uniswap-hooks/base/BaseCustomAccounting.sol";

import {StepCurveHook} from "src/hooks/StepCurveHook.sol";
import {ForgeTest} from "../utils/ForgeTest.sol";

/**
 * @title StepCurveHandler
 * @notice Drives the hook through random sequences of deposits, withdrawals, swaps in all four directions and
 * sell-then-buy-back round trips. It keeps an independent ledger of every token that crossed the hook's boundary, and
 * counts anything that broke a per-call rule.
 */
contract StepCurveHandler is Test {
    uint160 internal constant MIN_LIMIT = TickMath.MIN_SQRT_PRICE + 1;
    uint160 internal constant MAX_LIMIT = TickMath.MAX_SQRT_PRICE - 1;

    StepCurveHook internal immutable hook;
    PoolSwapTest internal immutable router;
    PoolKey internal key;
    IERC20 internal immutable token0;
    IERC20 internal immutable token1;

    address[] public actors;

    /// @notice What the reserves must be if every token in and out was accounted for, built from balance changes only.
    uint256 public expected0;
    uint256 public expected1;

    /// @notice Times a deposit or withdrawal lowered the amount of either reserve behind one share. Must stay zero.
    uint256 public dilutions;
    /// @notice Times selling currency0 and buying the same amount straight back left the trader with more currency1.
    uint256 public profitableRoundTrips;

    uint256 public deposits;
    uint256 public withdrawals;
    uint256 public swaps;
    uint256 public roundTrips;

    constructor(StepCurveHook _hook, PoolSwapTest _router, PoolKey memory _key, uint256 seeded0, uint256 seeded1) {
        hook = _hook;
        router = _router;
        key = _key;
        token0 = IERC20(Currency.unwrap(_key.currency0));
        token1 = IERC20(Currency.unwrap(_key.currency1));
        expected0 = seeded0;
        expected1 = seeded1;

        for (uint256 i = 0; i < 3; i++) {
            address who = address(uint160(0xB000 + i));
            actors.push(who);
            deal(address(token0), who, 1e30);
            deal(address(token1), who, 1e30);
            vm.startPrank(who);
            token0.approve(address(hook), type(uint256).max);
            token1.approve(address(hook), type(uint256).max);
            vm.stopPrank();
        }
        deal(address(token0), address(this), 1e30);
        deal(address(token1), address(this), 1e30);
        token0.approve(address(router), type(uint256).max);
        token1.approve(address(router), type(uint256).max);
    }

    function actorCount() external view returns (uint256) {
        return actors.length;
    }

    function _balances(address who) private view returns (uint256, uint256) {
        return (token0.balanceOf(who), token1.balanceOf(who));
    }

    /// @dev Books the change in `who`'s balances against the ledger: what they lost went into the hook, and the reverse.
    function _book(address who, uint256 before0, uint256 before1) private {
        (uint256 after0, uint256 after1) = _balances(who);
        expected0 = after0 > before0 ? expected0 - (after0 - before0) : expected0 + (before0 - after0);
        expected1 = after1 > before1 ? expected1 - (after1 - before1) : expected1 + (before1 - after1);
    }

    function _checkNotDiluted(uint256 r0Before, uint256 r1Before, uint256 supplyBefore) private {
        (uint256 r0After, uint256 r1After) = hook.reserves();
        uint256 supplyAfter = hook.totalSupply();
        // r/supply after >= r/supply before, for each reserve, by cross-multiplication.
        if (r0After * supplyBefore < r0Before * supplyAfter || r1After * supplyBefore < r1Before * supplyAfter) {
            dilutions++;
        }
    }

    function deposit(uint256 actorSeed, uint256 amount0, uint256 amount1) external {
        address who = actors[actorSeed % actors.length];
        amount0 = bound(amount0, 1, 200e18);
        amount1 = bound(amount1, 1, 200e18);

        (uint256 r0, uint256 r1) = hook.reserves();
        uint256 supply = hook.totalSupply();
        (uint256 b0, uint256 b1) = _balances(who);
        vm.prank(who);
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
            deposits++;
            _book(who, b0, b1);
            _checkNotDiluted(r0, r1, supply);
        } catch {}
    }

    function withdraw(uint256 actorSeed, uint256 shares) external {
        address who = actors[actorSeed % actors.length];
        uint256 balance = hook.balanceOf(who);
        if (balance == 0) return;
        shares = bound(shares, 1, balance);

        (uint256 r0, uint256 r1) = hook.reserves();
        uint256 supply = hook.totalSupply();
        (uint256 b0, uint256 b1) = _balances(who);
        vm.prank(who);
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
            withdrawals++;
            _book(who, b0, b1);
            _checkNotDiluted(r0, r1, supply);
        } catch {}
    }

    /// @dev Any direction, either side fixed. An exact-output amount is drawn up to the whole output reserve, so runs
    /// regularly empty one side of the pool, the state a ladder AMM is most likely to mis-account.
    function swap(bool zeroForOne, bool exactInput, uint256 amount) external {
        (uint256 r0, uint256 r1) = hook.reserves();
        uint256 outReserve = zeroForOne ? r1 : r0;
        if (exactInput) {
            amount = bound(amount, 1, 30e18);
        } else {
            if (outReserve == 0) return;
            amount = bound(amount, 1, outReserve);
        }

        (uint256 b0, uint256 b1) = _balances(address(this));
        try router.swap(
            key,
            SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: exactInput ? -int256(amount) : int256(amount),
                sqrtPriceLimitX96: zeroForOne ? MIN_LIMIT : MAX_LIMIT
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        ) {
            swaps++;
            _book(address(this), b0, b1);
        } catch {}
    }

    /// @dev Sell `amount` of currency0, then buy exactly that much back. The trader ends flat in currency0, so the
    /// round trip is profitable only if they hold more currency1 than they started with.
    function roundTrip(uint256 amount) external {
        amount = bound(amount, 1, 20e18);
        (uint256 b0, uint256 b1) = _balances(address(this));

        try router.swap(
            key,
            SwapParams({zeroForOne: true, amountSpecified: -int256(amount), sqrtPriceLimitX96: MIN_LIMIT}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        ) {
            _book(address(this), b0, b1);
        } catch {
            return;
        }

        (uint256 m0, uint256 m1) = _balances(address(this));
        try router.swap(
            key,
            SwapParams({zeroForOne: false, amountSpecified: int256(amount), sqrtPriceLimitX96: MAX_LIMIT}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        ) {
            _book(address(this), m0, m1);
            roundTrips++;
            (uint256 e0, uint256 e1) = _balances(address(this));
            if (e0 == b0 && e1 > b1) profitableRoundTrips++;
        } catch {}
    }
}

/**
 * @title StepCurveHookInvariantTest
 * @notice Stateful properties of the ladder pool that must hold after any sequence of deposits, withdrawals and swaps:
 * the reserves equal an independent ledger of every token in and out, the hook keeps nothing outside its claims and
 * the PoolManager can always pay those claims, shares are fully accounted for, joining or leaving never dilutes a
 * share, a round trip never pays the trader, and every holder can always get out.
 */
contract StepCurveHookInvariantTest is ForgeTest {
    StepCurveHook internal hook;
    StepCurveHandler internal handler;
    PoolKey internal poolKey;

    uint256 internal constant Q96 = 1 << 96;
    uint256 internal constant START_PRICE = 2 * Q96;
    uint256 internal constant STEP = Q96 / 100;
    uint256 internal constant MIN_PRICE = Q96 / 2;
    uint256 internal constant STEP_SIZE = 1e18;
    uint256 internal constant FEE_BPS = 30;
    uint256 internal constant MINIMUM_SHARES = 1_000;

    function setUp() public {
        setUpForge();

        hook = StepCurveHook(
            deployHookTo(
                "src/hooks/StepCurveHook.sol:StepCurveHook",
                Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG
                    | Hooks.BEFORE_SWAP_FLAG | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG,
                abi.encode(
                    address(manager), START_PRICE, STEP, MIN_PRICE, STEP_SIZE, FEE_BPS, "Step Curve LP", "STEP-LP"
                )
            )
        );
        poolKey = PoolKey({currency0: currency0, currency1: currency1, fee: 0, tickSpacing: 60, hooks: IHooks(address(hook))});
        manager.initialize(poolKey, SQRT_PRICE_1_1);

        handler = new StepCurveHandler(hook, swapRouter, poolKey, 50e18, 100e18);

        // Seed the pool through one of the handler's actors, so every share in existence is one the invariants track.
        address seeder = handler.actors(0);
        vm.prank(seeder);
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

        bytes4[] memory selectors = new bytes4[](4);
        selectors[0] = StepCurveHandler.deposit.selector;
        selectors[1] = StepCurveHandler.withdraw.selector;
        selectors[2] = StepCurveHandler.swap.selector;
        selectors[3] = StepCurveHandler.roundTrip.selector;
        targetSelector(FuzzSelector({addr: address(handler), selectors: selectors}));
        targetContract(address(handler));
    }

    /// @notice The reserves are exactly what flowed in less what flowed out; nothing appears or vanishes in between.
    function invariant_reservesMatchTheLedger() public view {
        (uint256 r0, uint256 r1) = hook.reserves();
        assertEq(r0, handler.expected0(), "currency0 reserve != ledger");
        assertEq(r1, handler.expected1(), "currency1 reserve != ledger");
    }

    /// @notice The hook keeps its reserves as PoolManager claims only, and the PoolManager holds the tokens to pay them.
    function invariant_reservesAreFullyBacked() public view {
        IERC20 t0 = IERC20(Currency.unwrap(currency0));
        IERC20 t1 = IERC20(Currency.unwrap(currency1));
        assertEq(t0.balanceOf(address(hook)), 0, "currency0 stranded in the hook");
        assertEq(t1.balanceOf(address(hook)), 0, "currency1 stranded in the hook");
        (uint256 r0, uint256 r1) = hook.reserves();
        assertGe(t0.balanceOf(address(manager)), r0, "currency0 claims exceed what the PoolManager holds");
        assertGe(t1.balanceOf(address(manager)), r1, "currency1 claims exceed what the PoolManager holds");
    }

    /// @notice Supply is exactly the holders' balances plus the locked minimum, and the minimum is minted once.
    function invariant_sharesAreFullyAccountedFor() public view {
        uint256 sum = hook.balanceOf(address(hook));
        for (uint256 i = 0; i < handler.actorCount(); i++) {
            sum += hook.balanceOf(handler.actors(i));
        }
        assertEq(sum, hook.totalSupply(), "supply != sum of balances");
        assertEq(hook.balanceOf(address(hook)), MINIMUM_SHARES, "the locked minimum changed");
    }

    /// @notice Joining or leaving never lowers either reserve behind an existing share: rounding favours the pool.
    function invariant_joiningOrLeavingNeverDilutes() public view {
        assertEq(handler.dilutions(), 0, "a deposit or withdrawal diluted existing shares");
    }

    /// @notice Selling currency0 and buying it straight back never leaves the trader with more currency1.
    function invariant_aRoundTripNeverPaysTheTrader() public view {
        assertEq(handler.profitableRoundTrips(), 0, "a sell-then-buy-back round trip was profitable");
    }

    /// @notice The quote never leaves the ladder's constructor bounds.
    function invariant_theQuoteStaysOnTheLadder() public view {
        uint256 price = hook.currentPriceX96();
        assertGe(price, MIN_PRICE, "quote below the floor");
        assertLe(price, START_PRICE, "quote above the start");
    }

    /// @notice Solvency: every holder can redeem all of their shares, in order, and the locked minimum is what remains.
    /// A balance whose pro-rata slice of both reserves rounds to zero is dust the pool correctly refuses
    /// (`AmountTooSmall`). Run against a snapshot so the sequence continues untouched.
    function invariant_everyHolderCanExit() public {
        uint256 snapshot = vm.snapshotState();
        for (uint256 i = 0; i < handler.actorCount(); i++) {
            address who = handler.actors(i);
            uint256 shares = hook.balanceOf(who);
            if (shares == 0) continue;
            (uint256 r0, uint256 r1) = hook.reserves();
            uint256 supply = hook.totalSupply();
            if ((shares * r0) / supply == 0 && (shares * r1) / supply == 0) continue;
            vm.prank(who);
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
            assertEq(hook.balanceOf(who), 0, "a holder could not redeem every share");
        }
        vm.revertToState(snapshot);
    }

    /// @notice A run that never managed a single action would pass every invariant vacuously; refuse that.
    function afterInvariant() public view {
        assertGt(
            handler.deposits() + handler.withdrawals() + handler.swaps() + handler.roundTrips(),
            0,
            "the handler never acted"
        );
    }
}
