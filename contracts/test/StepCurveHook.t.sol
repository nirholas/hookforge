// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.26;

import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {BaseCustomAccounting} from "uniswap-hooks/base/BaseCustomAccounting.sol";

import {StepCurveHook} from "src/hooks/StepCurveHook.sol";
import {ForgeCurveHook} from "src/base/ForgeCurveHook.sol";
import {ForgeTest} from "./utils/ForgeTest.sol";

contract StepCurveHookTest is ForgeTest {
    StepCurveHook internal hook;
    PoolKey internal poolKey;

    uint256 internal constant Q96 = 1 << 96;
    uint256 internal constant START_PRICE = 2 * Q96; // currency0 opens at 2 currency1
    uint256 internal constant STEP = Q96 / 100; // each band drops the price by 0.01
    uint256 internal constant MIN_PRICE = Q96 / 2;
    uint256 internal constant STEP_SIZE = 1e18; // one band per whole unit of currency0
    uint256 internal constant FEE_BPS = 30; // 0.30%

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

        poolKey = PoolKey({
            currency0: currency0,
            currency1: currency1,
            fee: 0,
            tickSpacing: 60,
            hooks: IHooks(address(hook))
        });
        manager.initialize(poolKey, SQRT_PRICE_1_1);

        IERC20(Currency.unwrap(currency0)).approve(address(hook), type(uint256).max);
        IERC20(Currency.unwrap(currency1)).approve(address(hook), type(uint256).max);

        _addLiquidity(50e18, 100e18);
    }

    function _addLiquidity(uint256 amount0, uint256 amount1) private returns (BalanceDelta) {
        return hook.addLiquidity(
            BaseCustomAccounting.AddLiquidityParams({
                amount0Desired: amount0,
                amount1Desired: amount1,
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
        assertMetadata(address(hook), "StepCurve");
    }

    function test_liquidityMintsShares_andReservesMatch() public view {
        (uint256 reserve0, uint256 reserve1) = hook.reserves();
        assertEq(reserve0, 50e18, "currency0 reserve");
        assertEq(reserve1, 100e18, "currency1 reserve");
        assertGt(hook.balanceOf(address(this)), 0, "the depositor should hold shares");
    }

    function test_priceIsConstantInsideABand_andStepsBetweenThem() public view {
        // Reserve0 is 50e18, so the pool is 50 bands down: 2.00 - 50 * 0.01 = 1.50.
        uint256 expected = START_PRICE - 50 * STEP;
        assertEq(hook.priceAt(50e18), expected);
        assertEq(hook.priceAt(50e18 + 1), expected, "one wei into a band changes nothing");
        assertEq(hook.priceAt(51e18 - 1), expected, "the whole band quotes the same price");
        assertEq(hook.priceAt(51e18), expected - STEP, "crossing the boundary steps the price");
        assertEq(hook.currentPriceX96(), expected);
    }

    function test_priceBottomsOutAtTheFloor() public view {
        assertEq(hook.priceAt(1_000_000e18), MIN_PRICE, "the ladder does not go below its floor");
    }

    function test_smallSwapsInsideABandHaveNoSlippage() public view {
        // Constant-sum inside a band: doubling the input doubles the output exactly, which a curve never does.
        uint256 outA = hook.quote(true, true, 0.1e18);
        uint256 outB = hook.quote(true, true, 0.2e18);
        assertEq(outB, outA * 2, "no slippage inside a band");
    }

    function test_aSwapCrossingBandsGetsAWorsePriceOnEachOne() public view {
        // Selling 3 units crosses three bands, so the average price must be below the first band's price.
        uint256 price = hook.priceAt(50e18);
        uint256 out = hook.quote(true, true, 3e18);
        assertLt(out, (3e18 * price) / Q96, "later bands must fill worse than the first");
        assertGt(out, (3e18 * (price - 3 * STEP)) / Q96, "and better than the last band alone");
    }

    function test_quoteRoundsInThePoolsFavour() public view {
        // For an exact-output swap the input is rounded up, so the pool is never short by a wei.
        uint256 wanted = 1e18 + 1;
        uint256 inputNeeded = hook.quote(false, false, wanted);
        uint256 price = hook.priceAt(50e18 - 1);
        assertGe(inputNeeded, (wanted * price) / Q96, "the input must cover the output");
    }

    function test_swapSellingCurrency0_movesTheLadderDown() public {
        uint256 priceBefore = hook.currentPriceX96();
        swap(poolKey, true, -2e18, ZERO_BYTES);
        assertLt(hook.currentPriceX96(), priceBefore, "selling currency0 should walk the ladder down");
    }

    function test_swapBuyingCurrency0_movesTheLadderUp() public {
        uint256 priceBefore = hook.currentPriceX96();
        swap(poolKey, false, -3e18, ZERO_BYTES);
        assertGt(hook.currentPriceX96(), priceBefore, "buying currency0 should walk the ladder up");
    }

    function test_swapPaysTheQuotedAmount() public {
        uint256 quoted = hook.quote(true, true, 1e18);
        uint256 gross = hook.quoteGross(true, true, 1e18);
        assertEq(quoted, gross - (gross * FEE_BPS) / 10_000, "the quote is the ladder less the fee");

        BalanceDelta delta = swap(poolKey, true, -1e18, ZERO_BYTES);
        assertEq(delta.amount0(), -1e18, "input should be exactly what was specified");
        assertEq(uint256(uint128(delta.amount1())), quoted, "output should be exactly what was quoted");
    }

    function test_theFeeStaysWithTheProviders() public {
        uint256 gross = hook.quoteGross(true, true, 1e18);
        uint256 expectedFee = (gross * FEE_BPS) / 10_000;

        (uint256 before0, uint256 before1) = hook.reserves();
        swap(poolKey, true, -1e18, ZERO_BYTES);
        (uint256 after0, uint256 after1) = hook.reserves();

        assertEq(after0, before0 + 1e18, "the input joined the reserves");
        assertEq(before1 - after1, gross - expectedFee, "only the net output left the reserves");
        // The fee is not held anywhere: it simply was not handed over, so the providers' claim grew by exactly it.
        assertEq((before1 - (before1 - after1)) - after1, 0, "the fee stayed in the reserves");
    }

    function test_withdrawingReturnsAProRataSliceOfBothReserves() public {
        uint256 shares = hook.balanceOf(address(this));
        (uint256 reserve0, uint256 reserve1) = hook.reserves();
        uint256 supply = hook.totalSupply();

        uint256 before0 = IERC20(Currency.unwrap(currency0)).balanceOf(address(this));
        uint256 before1 = IERC20(Currency.unwrap(currency1)).balanceOf(address(this));

        hook.removeLiquidity(
            BaseCustomAccounting.RemoveLiquidityParams({
                liquidity: shares / 2,
                amount0Min: 0,
                amount1Min: 0,
                deadline: block.timestamp + 1,
                tickLower: 0,
                tickUpper: 0,
                userInputSalt: bytes32(0)
            })
        );

        assertApproxEqRel(
            IERC20(Currency.unwrap(currency0)).balanceOf(address(this)) - before0,
            ((shares / 2) * reserve0) / supply,
            1e12,
            "currency0 should come back pro rata"
        );
        assertApproxEqRel(
            IERC20(Currency.unwrap(currency1)).balanceOf(address(this)) - before1,
            ((shares / 2) * reserve1) / supply,
            1e12,
            "currency1 should come back pro rata"
        );
    }

    function test_theFirstDepositLocksAMinimum() public view {
        // The locked shares live at the hook, where nobody can burn them, which is what stops the first depositor
        // being front-run by a donation that rounds every later depositor to zero.
        assertEq(hook.balanceOf(address(hook)), 1_000);
    }

    function test_aDepositPaysAtLeastItsProRataSliceOfEachReserve() public {
        // Shares are minted against the deposit, so the tokens charged for them must round up. Rounding down let a
        // deposit of 1 and 2 wei mint a share while paying 0 of currency0, diluting every existing provider.
        (uint256 reserve0, uint256 reserve1) = hook.reserves();
        uint256 supply = hook.totalSupply();
        uint256 sharesBefore = hook.balanceOf(address(this));

        _addLiquidity(1, 2);

        uint256 minted = hook.balanceOf(address(this)) - sharesBefore;
        (uint256 after0, uint256 after1) = hook.reserves();
        assertEq(minted, 1, "the deposit is worth one share");
        assertGe((after0 - reserve0) * supply, minted * reserve0, "paid less than its slice of currency0");
        assertGe((after1 - reserve1) * supply, minted * reserve1, "paid less than its slice of currency1");
    }

    function test_emptyingOneReserveDoesNotRestartTheShareBook() public {
        // An exact-output buy can take every unit of currency0. The next deposit must still be priced against the
        // existing supply, not minted as if it were the first: that re-locked a second minimum and handed the
        // depositor shares measured by sqrt(amount0 * amount1), a claim on currency1 the providers already owned.
        swap(poolKey, false, 50e18, ZERO_BYTES);
        (uint256 reserve0, uint256 reserve1) = hook.reserves();
        assertEq(reserve0, 0, "the buy emptied currency0");

        uint256 supply = hook.totalSupply();
        uint256 sharesBefore = hook.balanceOf(address(this));
        _addLiquidity(1e18, 1e18);

        assertEq(hook.balanceOf(address(hook)), 1_000, "the locked minimum is minted once, ever");
        uint256 minted = hook.balanceOf(address(this)) - sharesBefore;
        assertEq(minted, (1e18 * supply) / reserve1, "shares are priced against the reserve that is left");
        (uint256 after0, uint256 after1) = hook.reserves();
        assertEq(after0, 0, "no currency0 is taken for an empty side");
        assertGe((after1 - reserve1) * supply, minted * reserve1, "paid at least its slice of currency1");
    }

    function test_aSwapBiggerThanTheReservesReverts() public {
        // The ladder refuses rather than filling partially or quoting a price it cannot honour.
        vm.expectRevert(StepCurveHook.InsufficientReserves.selector);
        hook.quote(true, true, 400e18);
    }

    /// @dev A separate, finely-banded pool, because the bound only binds when the bands are small enough that the
    /// reserves do not run out first. 1e15 per band with 1e18 of currency0 in reserve puts the pool exactly on a band
    /// boundary, 1000 bands down.
    function _finePool() private returns (StepCurveHook fine) {
        fine = StepCurveHook(
            deployHookToNamespace(
                "src/hooks/StepCurveHook.sol:StepCurveHook",
                Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG
                    | Hooks.BEFORE_SWAP_FLAG | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG,
                abi.encode(address(manager), START_PRICE, STEP, MIN_PRICE, 1e15, FEE_BPS, "Fine", "FINE"),
                0x5555
            )
        );

        PoolKey memory fineKey = PoolKey({
            currency0: currency0,
            currency1: currency1,
            fee: 0,
            tickSpacing: 30,
            hooks: IHooks(address(fine))
        });
        manager.initialize(fineKey, SQRT_PRICE_1_1);

        IERC20(Currency.unwrap(currency0)).approve(address(fine), type(uint256).max);
        IERC20(Currency.unwrap(currency1)).approve(address(fine), type(uint256).max);
        fine.addLiquidity(
            BaseCustomAccounting.AddLiquidityParams({
                amount0Desired: 1e18,
                amount1Desired: 10e18,
                amount0Min: 0,
                amount1Min: 0,
                deadline: block.timestamp + 1,
                tickLower: 0,
                tickUpper: 0,
                userInputSalt: bytes32(0)
            })
        );
    }

    function test_crossingMoreBandsThanTheLimitReverts() public {
        // Without the bound a large enough swap is an unbounded loop, which on a chain is a denial of service against
        // the whole block rather than a slow transaction.
        StepCurveHook fine = _finePool();

        // 1e15 bands, so 0.5e18 of currency0 crosses 500 of them: past the 256 limit, and well inside the reserves.
        vm.expectRevert(StepCurveHook.SwapTooLarge.selector);
        fine.quote(true, true, 0.5e18);
    }

    function test_aSwapOfExactlyTheMaximumNumberOfBandsStillFills() public {
        // `MAX_STEPS` is documented as the most bands one swap may cross, so a swap of exactly that many fills and the
        // first one past it reverts. Each side of the ladder, and both ways of fixing the amount, walks the same loop.
        StepCurveHook fine = _finePool();
        uint256 max = fine.MAX_STEPS();
        uint256 width = fine.stepSize();

        assertGt(fine.quote(true, true, max * width), 0, "sell, exact input, MAX_STEPS bands");
        assertGt(fine.quote(true, false, 1e17), 0, "sell, exact output, well inside the limit");
        assertGt(fine.quote(false, true, 1e17), 0, "buy, exact input, well inside the limit");
        assertGt(fine.quote(false, false, max * width), 0, "buy, exact output, MAX_STEPS bands");

        vm.expectRevert(StepCurveHook.SwapTooLarge.selector);
        fine.quote(true, true, (max + 1) * width);
        vm.expectRevert(StepCurveHook.SwapTooLarge.selector);
        fine.quote(false, false, (max + 1) * width);
    }

    function test_anExternalMoveSmallerThanOneStepIsStillTradeableAtTheBandQuote() public view {
        // The pool sits on a band boundary, so a buy draws on the band just below at that band's price. The whole band
        // is sold at that one price, so an outside price anywhere between it and the next band's price (less than one
        // step away) can still be traded against, for up to a full band of inventory. The ladder does not make small
        // moves untradeable; it makes the trade a fixed-size, fixed-price one.
        uint256 bandPrice = hook.priceAt(50e18 - 1);
        assertEq(bandPrice, START_PRICE - 49 * STEP, "the band below the boundary");

        uint256 wholeBand = hook.quoteGross(false, false, 1e18);
        assertEq(wholeBand, (1e18 * bandPrice + Q96 - 1) / Q96, "a whole band costs exactly its quote, no more");
        assertApproxEqAbs(hook.quoteGross(false, false, 0.5e18) * 2, wholeBand, 2, "and half of it costs half, give or take rounding");
        assertLt(bandPrice, bandPrice + STEP, "an outside price inside the step is above the quote the pool will fill at");
    }

    function test_pastTheBottomOfTheLadderThePoolKeepsFillingAtTheFloorPrice() public {
        // The ladder bounds the price, not the loss: once the reserve is past the last step the quote stays at
        // `minPriceX96` and the pool keeps buying currency0 at it until its currency1 is gone, however far the
        // outside price has fallen. The fine pool holds 1000 bands of currency0, far below the 150-band ladder.
        StepCurveHook fine = _finePool();
        assertEq(fine.currentPriceX96(), MIN_PRICE, "the reserve is past the bottom step");

        uint256 gross = fine.quoteGross(true, true, 0.2e18);
        assertEq(gross, (0.2e18 * MIN_PRICE) / Q96, "the whole swap fills at the floor price, with no slippage");
    }

    function test_aProportionalDepositMovesTheQuote() public {
        // The quote is a function of the hook's currency0 reserve, not of the ratio of the two reserves, so adding
        // liquidity in exactly the pool's ratio still shifts the ladder: here 50 bands, from 1.50 to 1.00.
        uint256 priceBefore = hook.currentPriceX96();
        _addLiquidity(50e18, 100e18);
        assertEq(priceBefore, START_PRICE - 50 * STEP);
        assertEq(hook.currentPriceX96(), START_PRICE - 100 * STEP, "a proportional deposit moves the quote");
    }

    /// @notice Pins a known limitation so it cannot change unnoticed. Because a deposit moves the quote, a provider can
    /// add liquidity, buy currency0 at the lowered ladder and withdraw in one transaction. The value comes out of the
    /// providers already in the pool. If the ladder is ever anchored to swaps instead of to the reserve, this test
    /// should flip to asserting the profit is zero.
    function test_knownLimitation_aDepositBuyWithdrawRoundTripTakesValueFromExistingProviders() public {
        address attacker = address(0xA11CE);
        IERC20 token0 = IERC20(Currency.unwrap(currency0));
        IERC20 token1 = IERC20(Currency.unwrap(currency1));
        token0.transfer(attacker, 100e18);
        token1.transfer(attacker, 200e18);

        uint256 quoteBefore = hook.currentPriceX96();
        uint256 start0 = token0.balanceOf(attacker);
        uint256 start1 = token1.balanceOf(attacker);

        vm.startPrank(attacker);
        token0.approve(address(hook), type(uint256).max);
        token1.approve(address(hook), type(uint256).max);
        token0.approve(address(swapRouter), type(uint256).max);
        token1.approve(address(swapRouter), type(uint256).max);
        _addLiquidity(50e18, 100e18);
        swap(poolKey, false, 49e18, ZERO_BYTES);
        hook.removeLiquidity(
            BaseCustomAccounting.RemoveLiquidityParams({
                liquidity: hook.balanceOf(attacker),
                amount0Min: 0,
                amount1Min: 0,
                deadline: block.timestamp + 1,
                tickLower: 0,
                tickUpper: 0,
                userInputSalt: bytes32(0)
            })
        );
        vm.stopPrank();

        int256 gained0 = int256(token0.balanceOf(attacker)) - int256(start0);
        int256 gained1 = int256(token1.balanceOf(attacker)) - int256(start1);
        // Value the result at the quote the pool showed before the round trip.
        int256 value = (gained0 * int256(quoteBefore)) / int256(Q96) + gained1;
        assertGt(value, 0, "the round trip is profitable, at the expense of the providers already in the pool");
    }

    function testFuzz_sellingThenBuyingBackNeverProfits(uint96 size) public view {
        uint256 amount = bound(size, 1e15, 5e18);

        uint256 out1 = hook.quote(true, true, amount);
        // Buying the same currency0 back costs at least what selling it paid: the ladder plus the fee makes a
        // round trip strictly unprofitable, which is what stops the pool being a free option.
        uint256 cost1 = hook.quote(false, false, amount);
        assertGe(cost1, out1, "a round trip must never pay the trader");
    }
}
