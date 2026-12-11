// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.26;

import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {CustomRevert} from "@uniswap/v4-core/src/libraries/CustomRevert.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {BaseCustomAccounting} from "uniswap-hooks/base/BaseCustomAccounting.sol";

import {YieldSpaceHook} from "src/hooks/YieldSpaceHook.sol";
import {ForgeTest} from "./utils/ForgeTest.sol";

contract YieldSpaceHookTest is ForgeTest {
    YieldSpaceHook internal hook;
    PoolKey internal poolKey;

    uint160 internal constant FLAGS = uint160(
        Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG
            | Hooks.BEFORE_SWAP_FLAG | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG
    );
    uint256 internal constant FEE_BPS = 10;
    uint256 internal maturity;

    function setUp() public {
        setUpForge();
        vm.warp(1_800_000_000);
        maturity = block.timestamp + 180 days;

        hook = YieldSpaceHook(
            deployHookTo(
                "src/hooks/YieldSpaceHook.sol:YieldSpaceHook",
                FLAGS,
                abi.encode(address(manager), maturity, FEE_BPS, "Yield LP", "YS-LP")
            )
        );

        poolKey = PoolKey(currency0, currency1, 0, 60, IHooks(address(hook)));
        manager.initialize(poolKey, SQRT_PRICE_1_1);

        IERC20(Currency.unwrap(currency0)).approve(address(hook), type(uint256).max);
        IERC20(Currency.unwrap(currency1)).approve(address(hook), type(uint256).max);
        _add(100e18, 100e18);
    }

    function _add(uint256 a0, uint256 a1) private {
        hook.addLiquidity(
            BaseCustomAccounting.AddLiquidityParams({
                amount0Desired: a0,
                amount1Desired: a1,
                amount0Min: 0,
                amount1Min: 0,
                deadline: block.timestamp + 1,
                tickLower: 0,
                tickUpper: 0,
                userInputSalt: bytes32(0)
            })
        );
    }

    function test_metadata() public view {
        assertMetadata(address(hook), "YieldSpace");
    }

    function test_theMaturityMustBeInTheFuture() public {
        vm.expectRevert(YieldSpaceHook.MaturityInThePast.selector);
        deployHookToNamespace(
            "src/hooks/YieldSpaceHook.sol:YieldSpaceHook",
            FLAGS,
            abi.encode(address(manager), block.timestamp, FEE_BPS, "x", "X"),
            0x9999
        );
    }

    function test_theExponentRisesTowardsOneAsMaturityApproaches() public {
        uint256 far = hook.exponent().unwrap();

        vm.warp(maturity - 30 days);
        uint256 near = hook.exponent().unwrap();
        assertGt(near, far, "the exponent should rise as maturity approaches");

        vm.warp(maturity);
        assertEq(hook.exponent().unwrap(), 1e18, "at maturity the curve is constant-sum");
    }

    function test_atMaturityThePoolTradesOneForOne() public {
        vm.warp(maturity);
        // x + y = k, so a swap gives back exactly what it put in, less the fee.
        uint256 out = hook.quoteGross(true, true, 1e18);
        assertApproxEqRel(out, 1e18, 1e12, "a matured pool trades at par");
    }

    function test_beforeMaturityTheClaimTradesAtADiscount() public {
        // Push the pool so it holds more of the claim than the underlying, which is what a discount looks like.
        swap(poolKey, false, -20e18, ZERO_BYTES);

        uint256 rate = hook.impliedRate();
        assertGt(rate, 0, "a pool holding the claim at a discount should quote a positive rate");
        assertLt(rate, 5e18, "and not an absurd one");
    }

    function test_theRateFallsToZeroAtMaturity() public {
        swap(poolKey, false, -20e18, ZERO_BYTES);
        assertGt(hook.impliedRate(), 0);

        vm.warp(maturity);
        assertEq(hook.impliedRate(), 0, "there is no rate left once there is no time left");
    }

    function test_theInvariantIsNeverReducedByASwap() public {
        uint256 before = hook.invariant();
        swap(poolKey, true, -5e18, ZERO_BYTES);
        assertGe(hook.invariant(), before, "a swap must never reduce the invariant");
    }

    function test_swapPaysExactlyTheQuote() public {
        uint256 quoted = hook.quote(true, true, 1e18);
        BalanceDelta delta = swap(poolKey, true, -1e18, ZERO_BYTES);
        assertEq(delta.amount0(), -1e18, "input is what was specified");
        assertEq(uint256(uint128(delta.amount1())), quoted, "output is exactly what was quoted");
    }

    function test_convergenceIsTheCurveRatherThanAnArbitrage() public {
        // The property the hook exists for. Hold the reserves still and let time pass: the price the pool quotes for
        // the claim rises towards par on its own, with nobody trading against it.
        swap(poolKey, false, -20e18, ZERO_BYTES);
        uint256 early = hook.quoteGross(true, true, 1e18);

        vm.warp(maturity - 1 days);
        uint256 late = hook.quoteGross(true, true, 1e18);

        assertLt(late, early, "as maturity nears, a unit of the underlying buys less of the claim: it has converged");
    }

    function test_buyingMoreThanTheReservesReverts() public {
        vm.expectRevert(YieldSpaceHook.InsufficientReserves.selector);
        hook.quote(true, false, 200e18);
    }

    function test_aRealRoundTripLosesMoney() public {
        uint256 start0 = IERC20(Currency.unwrap(currency0)).balanceOf(address(this));
        BalanceDelta out = swap(poolKey, true, -1e18, ZERO_BYTES);
        swap(poolKey, false, -int256(uint256(uint128(out.amount1()))), ZERO_BYTES);
        assertLt(IERC20(Currency.unwrap(currency0)).balanceOf(address(this)), start0, "a round trip costs the fee");
    }

    function testFuzz_quotesAreMonotoneInSize(uint96 a, uint96 b) public view {
        uint256 small = bound(a, 1e15, 5e18);
        uint256 large = bound(b, small, 30e18);
        assertGe(hook.quote(true, true, large), hook.quote(true, true, small), "more in, no less out");
    }

    function testFuzz_theInvariantHoldsAcrossAnySwap(uint96 size, bool zeroForOne) public {
        uint256 amount = bound(size, 1e15, 20e18);
        uint256 before = hook.invariant();
        swap(poolKey, zeroForOne, -int256(amount), ZERO_BYTES);
        assertGe(hook.invariant(), before, "the invariant only ever grows, by the fee");
    }

    /// @dev A hook for a claim maturing `daysOut` days from now, funded 100/100 and ready to swap through.
    function _farHook(uint256 daysOut, uint160 namespace) private returns (YieldSpaceHook far, PoolKey memory farKey) {
        far = YieldSpaceHook(
            deployHookToNamespace(
                "src/hooks/YieldSpaceHook.sol:YieldSpaceHook",
                FLAGS,
                abi.encode(address(manager), block.timestamp + daysOut * 1 days, FEE_BPS, "Far LP", "FAR-LP"),
                namespace
            )
        );
        farKey = PoolKey(currency0, currency1, 0, 120, IHooks(address(far)));
        manager.initialize(farKey, SQRT_PRICE_1_1);
        IERC20(Currency.unwrap(currency0)).approve(address(far), type(uint256).max);
        IERC20(Currency.unwrap(currency1)).approve(address(far), type(uint256).max);
        far.addLiquidity(
            BaseCustomAccounting.AddLiquidityParams({
                amount0Desired: 100e18,
                amount1Desired: 100e18,
                amount0Min: 0,
                amount1Min: 0,
                deadline: block.timestamp + 1,
                tickLower: 0,
                tickUpper: 0,
                userInputSalt: bytes32(0)
            })
        );
    }

    function test_aClaimMoreThanAYearOutStillQuotesNearPar() public {
        // The time term is clamped, so a claim maturing 400 days out is priced as paper a little under a year out.
        // Balanced reserves of a claim at par must trade close to one for one, whatever the maturity.
        (YieldSpaceHook far, PoolKey memory farKey) = _farHook(400, 0x7777);

        uint256 quoted = far.quote(true, true, 1e18);
        assertApproxEqRel(quoted, 1e18, 0.05e18, "1 unit in at balanced reserves must not pay out a large share of the pool");

        BalanceDelta delta = swap(farKey, true, -1e18, ZERO_BYTES);
        assertApproxEqRel(uint256(uint128(delta.amount1())), 1e18, 0.05e18, "and the executed swap pays the same");
    }

    function test_theQuoteIsContinuousAcrossTheOneYearClamp() public {
        // Just inside and just outside the clamp the pool must quote the same thing, give or take the day of drift.
        (YieldSpaceHook inside,) = _farHook(364, 0x8888);
        (YieldSpaceHook outside,) = _farHook(366, 0x9998);
        assertApproxEqRel(inside.quote(true, true, 1e18), outside.quote(true, true, 1e18), 0.01e18);
    }

    function test_oneHookServesOnePool() public {
        // The first pool to initialize binds the hook. A second pool key naming the same hook is refused.
        PoolKey memory second = PoolKey(currency0, currency1, 0, 120, IHooks(address(hook)));
        vm.expectRevert(
            abi.encodeWithSelector(
                CustomRevert.WrappedError.selector,
                address(hook),
                IHooks.beforeInitialize.selector,
                abi.encodeWithSelector(BaseCustomAccounting.AlreadyInitialized.selector),
                abi.encodeWithSelector(Hooks.HookCallFailed.selector)
            )
        );
        manager.initialize(second, SQRT_PRICE_1_1);
    }

    function test_liquidityCanOnlyBeAddedThroughTheHook() public {
        vm.expectRevert(
            abi.encodeWithSelector(
                CustomRevert.WrappedError.selector,
                address(hook),
                IHooks.beforeAddLiquidity.selector,
                abi.encodeWithSelector(BaseCustomAccounting.LiquidityOnlyViaHook.selector),
                abi.encodeWithSelector(Hooks.HookCallFailed.selector)
            )
        );
        modifyLiquidityRouter.modifyLiquidity(
            poolKey, ModifyLiquidityParams({tickLower: -60, tickUpper: 60, liquidityDelta: 1e18, salt: 0}), ZERO_BYTES
        );
    }

    function test_theFirstDepositMintsSharesToTheCallerAndLocksAThousand() public view {
        // sqrt(100e18 * 100e18) = 100e18 shares, of which 1000 stay in the hook for good.
        assertEq(hook.balanceOf(address(this)), 100e18 - 1_000, "the depositor holds the rest");
        assertEq(hook.balanceOf(address(hook)), 1_000, "the minimum is locked in the hook");
        assertEq(hook.totalSupply(), 100e18);
    }

    function test_theKeysFeeFieldIsNeverCharged() public {
        // A key that advertises a 0.30% fee: the hook replaces the swap, so only swapFeeBps applies.
        YieldSpaceHook priced = YieldSpaceHook(
            deployHookToNamespace(
                "src/hooks/YieldSpaceHook.sol:YieldSpaceHook",
                FLAGS,
                abi.encode(address(manager), block.timestamp + 180 days, FEE_BPS, "Priced LP", "PR-LP"),
                0xAAA1
            )
        );
        PoolKey memory pricedKey = PoolKey(currency0, currency1, 3000, 60, IHooks(address(priced)));
        manager.initialize(pricedKey, SQRT_PRICE_1_1);
        IERC20(Currency.unwrap(currency0)).approve(address(priced), type(uint256).max);
        IERC20(Currency.unwrap(currency1)).approve(address(priced), type(uint256).max);
        priced.addLiquidity(
            BaseCustomAccounting.AddLiquidityParams({
                amount0Desired: 100e18,
                amount1Desired: 100e18,
                amount0Min: 0,
                amount1Min: 0,
                deadline: block.timestamp + 1,
                tickLower: 0,
                tickUpper: 0,
                userInputSalt: bytes32(0)
            })
        );

        uint256 quoted = priced.quote(true, true, 1e18);
        BalanceDelta delta = swap(pricedKey, true, -1e18, ZERO_BYTES);
        assertEq(uint256(uint128(delta.amount1())), quoted, "the trader receives the hook's quote, not that less 0.30%");
    }

    function test_aBalancedPoolQuotesNoRate() public view {
        // Reserves at one to one put the claim at par, so there is no discount and no yield to report.
        assertEq(hook.impliedRate(), 0);
    }

    function test_aOneWeiSwapCannotBuyMoreThanOneWei() public {
        // The balanced pool is at par, so a single wei in is worth at most a single wei out. The power function's
        // approximation error is thousands of wei at these reserves, and rounding it towards the trader once sold
        // that error for one wei of input.
        uint256 start0 = IERC20(Currency.unwrap(currency0)).balanceOf(address(this));
        BalanceDelta claimIn = swap(poolKey, false, -1, ZERO_BYTES);
        assertLe(
            uint256(uint128(claimIn.amount0())), 1, "one wei of the claim bought more than a wei of the underlying"
        );
        BalanceDelta underlyingIn = swap(poolKey, true, -1, ZERO_BYTES);
        assertLe(
            uint256(uint128(underlyingIn.amount1())), 1, "one wei of the underlying bought more than a wei of the claim"
        );
        assertLe(IERC20(Currency.unwrap(currency0)).balanceOf(address(this)), start0 + 1, "dust swaps paid the trader");
    }

    function testFuzz_aRoundTripNeverPaysTheTrader(uint96 size, bool zeroForOne) public {
        // Sell an amount, then buy exactly that amount back: the trader must end with no more of either currency.
        uint256 amount = bound(size, 1, 30e18);
        IERC20 tin = IERC20(Currency.unwrap(zeroForOne ? currency0 : currency1));
        IERC20 tout = IERC20(Currency.unwrap(zeroForOne ? currency1 : currency0));
        uint256 startIn = tin.balanceOf(address(this));
        uint256 startOut = tout.balanceOf(address(this));
        swap(poolKey, zeroForOne, -int256(amount), ZERO_BYTES);
        swap(poolKey, !zeroForOne, int256(amount), ZERO_BYTES);
        assertEq(tin.balanceOf(address(this)), startIn, "the input currency came back exactly");
        assertLe(tout.balanceOf(address(this)), startOut, "the round trip paid the trader");
    }

    function test_aLaterDepositPaysAtLeastItsProRataShareOfBothReserves() public {
        // Rounding a deposit down hands the depositor a fraction of a unit per side from everyone already in. Tiny
        // per deposit, but the direction is wrong, so the amounts taken are rounded up instead.
        swap(poolKey, true, -3e18, ZERO_BYTES);
        (uint256 r0, uint256 r1) = hook.reserves();
        uint256 supply = hook.totalSupply();
        uint256 before0 = IERC20(Currency.unwrap(currency0)).balanceOf(address(this));
        uint256 before1 = IERC20(Currency.unwrap(currency1)).balanceOf(address(this));
        uint256 sharesBefore = hook.balanceOf(address(this));

        _add(1e12, 1e12);

        uint256 minted = hook.balanceOf(address(this)) - sharesBefore;
        uint256 paid0 = before0 - IERC20(Currency.unwrap(currency0)).balanceOf(address(this));
        uint256 paid1 = before1 - IERC20(Currency.unwrap(currency1)).balanceOf(address(this));
        assertGt(minted, 0, "the deposit minted shares");
        assertGe(paid0 * supply, minted * r0, "paid less currency0 than the shares are worth");
        assertGe(paid1 * supply, minted * r1, "paid less currency1 than the shares are worth");
    }
}
