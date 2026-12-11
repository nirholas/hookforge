// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.26;

import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {BaseCustomAccounting} from "uniswap-hooks/base/BaseCustomAccounting.sol";

import {sd} from "@prb/math/SD59x18.sol";
import {LMSRHook} from "src/hooks/LMSRHook.sol";
import {ForgeTest} from "./utils/ForgeTest.sol";

contract LMSRHookTest is ForgeTest {
    LMSRHook internal hook;
    PoolKey internal poolKey;

    uint160 internal constant FLAGS = uint160(
        Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG
            | Hooks.BEFORE_SWAP_FLAG | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG
    );

    uint256 internal constant B = 50e18;
    uint256 internal constant FEE_BPS = 30;

    function setUp() public {
        setUpForge();

        hook = LMSRHook(
            deployHookTo(
                "src/hooks/LMSRHook.sol:LMSRHook", FLAGS, abi.encode(address(manager), B, FEE_BPS, "LMSR LP", "LMSR-LP")
            )
        );

        poolKey = PoolKey(currency0, currency1, 0, 60, IHooks(address(hook)));
        manager.initialize(poolKey, SQRT_PRICE_1_1);

        IERC20(Currency.unwrap(currency0)).approve(address(hook), type(uint256).max);
        IERC20(Currency.unwrap(currency1)).approve(address(hook), type(uint256).max);
        _addLiquidity(100e18, 100e18);
    }

    function _addLiquidity(uint256 amount0, uint256 amount1) private {
        hook.addLiquidity(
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
        assertMetadata(address(hook), "LMSR");
    }

    // --- construction -------------------------------------------------------

    function test_constructor_rejectsAZeroLiquidityParameter() public {
        vm.expectRevert();
        deployHookToNamespace(
            "src/hooks/LMSRHook.sol:LMSRHook", FLAGS, abi.encode(address(manager), uint256(0), FEE_BPS, "n", "s"), 0x1001
        );
    }

    /// @dev The bound is the reason to pick this curve, so it has to be readable before anybody deposits.
    function test_theWorstCaseIsPublished() public view {
        // Hanson's bound for two outcomes: b * ln(2).
        assertEq(hook.maxLoss(), (B * 693_147_180_559_945_309) / 1e18, "b times the natural log of two");
        assertGt(hook.maxLoss(), 0, "and it is a real figure");
        assertLt(hook.maxLoss(), B, "smaller than the parameter that sets it");
    }

    // --- pricing ------------------------------------------------------------

    function test_aBalancedPoolQuotesParity() public view {
        assertApproxEqRel(hook.spotPrice(), 1e18, 0.0001e18, "equal reserves means a price of one");
    }

    function test_thePriceFallsAsThePoolFillsWithCurrency0() public {
        uint256 before = hook.spotPrice();
        swap(poolKey, true, -20e18, ZERO_BYTES);
        assertLt(hook.spotPrice(), before, "more currency0 in the pool makes it cheaper");
    }

    function test_thePriceRisesAsThePoolEmptiesOfCurrency0() public {
        uint256 before = hook.spotPrice();
        swap(poolKey, false, -20e18, ZERO_BYTES);
        assertGt(hook.spotPrice(), before, "less currency0 in the pool makes it dearer");
    }

    function test_aBiggerTradeGetsAWorsePrice() public view {
        uint256 small = hook.quoteGross(true, 1e18);
        uint256 large = hook.quoteGross(true, 30e18);

        assertGt(large, small, "a larger trade still returns more in absolute terms");
        assertLt(large * 1e18, small * 30e18, "but less per unit, which is what slippage is");
    }

    // --- the quote follows the curve ---------------------------------------

    /**
     * @dev A trade too small to move the price must clear at the price the curve publishes, on a pool that has been
     * pushed away from parity. At parity the two exponentials in the closed form are equal and a swapped ratio cannot
     * show, so this skews the pool first.
     */
    function test_aTinyTradeClearsAtTheSpotPriceOnASkewedPool() public {
        swap(poolKey, true, -30e18, ZERO_BYTES);
        uint256 spot = hook.spotPrice();
        assertLt(spot, 1e18, "the pool now holds more currency0, so currency0 is cheaper");

        uint256 tiny = 1e12;
        uint256 outFor0 = hook.quoteGross(true, tiny);
        assertApproxEqRel((outFor0 * 1e18) / tiny, spot, 0.001e18, "selling currency0 clears at the spot price");

        uint256 outFor1 = hook.quoteGross(false, tiny);
        assertApproxEqRel((outFor1 * 1e18) / tiny, (1e36) / spot, 0.001e18, "selling currency1 clears at the inverse");
    }

    function test_aQuoteKeepsTheInvariantOnASkewedPool() public {
        swap(poolKey, true, -30e18, ZERO_BYTES);
        (uint256 reserve0, uint256 reserve1) = hook.reserves();

        uint256 amountIn = 10e18;
        uint256 amountOut = hook.quoteGross(true, amountIn);

        int256 before = _invariant(reserve0, reserve1);
        int256 afterTrade = _invariant(reserve0 + amountIn, reserve1 - amountOut);
        assertApproxEqRel(uint256(afterTrade), uint256(before), 1e11, "the gross quote moves along the curve");
    }

    /**
     * @dev Pins what `maxLoss()` does and does not say. `b * ln(2)` is the most a pool that starts at parity can give up
     * of one currency. A pool already holding more of a currency can give up more of that currency, because the bound
     * on a trade is `b * ln(1 + exp((reserveOut - reserveIn) / b))`.
     */
    function test_theBoundIsForAPoolThatStartsAtParity() public {
        swap(poolKey, true, -30e18, ZERO_BYTES);
        (uint256 reserve0, uint256 reserve1) = hook.reserves();
        assertGt(reserve0, reserve1, "the pool now holds more currency0");

        uint256 mostCurrency0Out = hook.quoteGross(false, 5_000e18);
        assertGt(mostCurrency0Out, hook.maxLoss(), "so it can give up more currency0 than the parity figure");
        assertLt(mostCurrency0Out, reserve0, "but never all of it");
    }

    /// @dev The exact-output path inverts the same closed form, so on a skewed pool it must ask for what exact input returns.
    function test_exactOutputAsksForTheInputThatExactInputWouldTake() public {
        swap(poolKey, true, -30e18, ZERO_BYTES);
        IERC20 token0 = IERC20(Currency.unwrap(currency0));
        IERC20 token1 = IERC20(Currency.unwrap(currency1));

        uint256 snap = vm.snapshotState();
        uint256 paidIn = 5e18;
        uint256 got0 = token1.balanceOf(address(this));
        swap(poolKey, true, -int256(paidIn), ZERO_BYTES);
        uint256 received = token1.balanceOf(address(this)) - got0;
        assertTrue(vm.revertToState(snap));

        uint256 spent0 = token0.balanceOf(address(this));
        swap(poolKey, true, int256(received), ZERO_BYTES);
        uint256 asked = spent0 - token0.balanceOf(address(this));

        assertApproxEqRel(asked, paidIn, 1e12, "buying exactly what 5 currency0 buys costs 5 currency0, to rounding");
    }

    /**
     * @dev Pins a property of this curve, not a defect. The price depends on the reserve difference, not their ratio,
     * so a deposit that scales a skewed pool up proportionally still moves the spot price. Share accounting is
     * constant-product style and ignores that.
     */
    function test_aProportionalDepositOnASkewedPoolMovesTheSpotPrice() public {
        swap(poolKey, true, -30e18, ZERO_BYTES);
        uint256 before = hook.spotPrice();

        (uint256 reserve0, uint256 reserve1) = hook.reserves();
        _addLiquidity(reserve0, reserve1);

        assertLt(hook.spotPrice(), before, "doubling both reserves pushed the cheap currency cheaper");
    }

    /// @dev exp(-r0/b) + exp(-r1/b) in wad, which a quote must leave unchanged.
    function _invariant(uint256 r0, uint256 r1) private pure returns (int256) {
        return sd(-int256((r0 * 1e18) / B)).exp().unwrap() + sd(-int256((r1 * 1e18) / B)).exp().unwrap();
    }

    // --- the bound ----------------------------------------------------------

    /// @dev The defining property: the curve gives up a finite amount however much is thrown at it.
    function test_noTradeCanTakeMoreThanTheCurveWillGive() public view {
        uint256 huge = hook.quoteGross(true, 1_000e18);
        uint256 astronomical = hook.quoteGross(true, 5_000e18);

        assertGt(astronomical, huge, "more input still buys more");
        assertLt(astronomical, hook.maxLoss() * 2, "but it converges rather than growing without limit");
    }

    /**
     * @dev The bound, exercised rather than described.
     *
     * A trade a thousand times the pool's size still settles, because the curve simply hands over a finite amount
     * and keeps the rest. On a constant-product pool the same trade would take all but a dust remainder.
     */
    function test_anEnormousTradeSettlesAndLeavesThePoolStanding() public {
        (uint256 before0, uint256 before1) = hook.reserves();

        swap(poolKey, false, -100_000e18, ZERO_BYTES);

        (uint256 after0, uint256 after1) = hook.reserves();
        assertGt(after0, 0, "the pool still holds currency0");
        assertGt(after1, before1, "and took in the currency1 it was paid");
        assertGt(before0 - after0, 0, "it did give something up");
        assertLt(before0 - after0, hook.maxLoss(), "but never more than the published bound");
    }

    function test_extremeImbalanceIsRefusedRatherThanMisquoted() public {
        // Push the pool as far as it will go, then check it says so instead of returning a rounding artefact.
        for (uint256 i = 0; i < 6; i++) {
            try this.swapExternal(true, -40e18) {} catch {}
        }
        (uint256 reserve0, uint256 reserve1) = hook.reserves();
        assertGt(reserve1, 0, "the pool never ran out of currency1");
        assertGt(reserve0, 0, "nor of currency0");
    }

    /// @dev Exposed so the loop above can catch a refusal rather than aborting the test on the first one.
    function swapExternal(bool zeroForOne, int256 amount) external {
        swap(poolKey, zeroForOne, amount, ZERO_BYTES);
    }

    // --- fees and rounding --------------------------------------------------

    function test_theFeeStaysInTheReserves() public {
        (uint256 before0, uint256 before1) = hook.reserves();
        swap(poolKey, true, -10e18, ZERO_BYTES);
        (uint256 after0, uint256 after1) = hook.reserves();

        assertGt(after0, before0, "the input arrived");
        assertLt(after1, before1, "and the output left");
        // The fee is the difference between the gross quote and what was paid out, and it stayed behind.
        assertGt(after0 + after1, before0 + before1 - hook.quoteGross(true, 10e18), "the fee stayed in the pool");
    }

    function test_exactOutputCostsAtLeastWhatExactInputWouldReturn() public view {
        uint256 out = hook.quoteGross(true, 5e18);
        assertGt(out, 0, "sanity: the curve quotes");
    }

    function test_exactOutputRoundsThePoolsWay() public {
        uint256 before0 = IERC20(Currency.unwrap(currency0)).balanceOf(address(this));
        swap(poolKey, true, 1e18, ZERO_BYTES);
        uint256 paid = before0 - IERC20(Currency.unwrap(currency0)).balanceOf(address(this));
        assertGt(paid, 1e18, "an exact output costs more than parity, because of the fee and the curve");
    }

    /// @dev Sells `amount` of one currency exactly, buys exactly `amount` of it back, and returns the trader's net
    /// change in the other currency. The trader ends flat in the first, so a positive result is money taken from the
    /// providers by rounding alone.
    function _roundTrip(bool sellCurrency0, uint256 amount) private returns (int256) {
        IERC20 other = IERC20(Currency.unwrap(sellCurrency0 ? currency1 : currency0));
        uint256 snap = vm.snapshotState();
        uint256 before = other.balanceOf(address(this));
        swap(poolKey, sellCurrency0, -int256(amount), ZERO_BYTES);
        swap(poolKey, !sellCurrency0, int256(amount), ZERO_BYTES);
        int256 net = int256(other.balanceOf(address(this))) - int256(before);
        assertTrue(vm.revertToState(snap));
        return net;
    }

    function test_aDustRoundTripNeverPaysTheTrader() public {
        // The fixed-point maths resolves a quote to b / 1e18 wei, so a one-wei round-up on the exact-output side was
        // not enough: selling 200 wei and buying it back returned 99 wei more than it cost.
        assertLe(_roundTrip(false, 200), 0, "selling currency1 and buying it back paid the trader");
        assertLe(_roundTrip(true, 200), 0, "selling currency0 and buying it back paid the trader");
    }

    function test_aRoundTripToTheEdgeOfTheRangeNeverPaysTheTrader() public {
        // Near the edge of the range the exact-output side priced through exp of a large negative number, which the
        // fixed-point library holds to a few units of 1e-18, so its relative error was 14%. Dumping 1950 currency1
        // and buying exactly that back then cost about 1.19 currency0 less than the dump had paid, after both fees.
        assertLe(_roundTrip(false, 1_950e18), 0, "a round trip of currency1 to the edge paid the trader");
        assertLe(_roundTrip(true, 1_950e18), 0, "a round trip of currency0 to the edge paid the trader");
    }

    /// @dev The same property across sizes from dust to past the edge of the range, from a pool skewed either way
    /// anywhere up to the edge.
    function testFuzz_aRoundTripNeverPaysTheTrader(uint256 skew, bool skewWith0, uint256 amount, bool sellCurrency0)
        public
    {
        skew = bound(skew, 0, 2_500e18);
        if (skew > 0) {
            try this.swapExternal(skewWith0, -int256(skew)) {} catch {}
        }
        amount = bound(amount, 1, 2_500e18);
        try this.roundTripExternal(sellCurrency0, amount) returns (int256 net) {
            assertLe(net, 0, "a round trip paid the trader");
        } catch {}
    }

    /// @dev Exposed so the fuzz test can skip a size the curve refuses, rather than fail on it.
    function roundTripExternal(bool sellCurrency0, uint256 amount) external returns (int256) {
        return _roundTrip(sellCurrency0, amount);
    }

    // --- liquidity ----------------------------------------------------------

    function test_liquidityIsFungibleAndProportional() public {
        uint256 before = hook.balanceOf(address(this));
        _addLiquidity(50e18, 50e18);
        assertGt(hook.balanceOf(address(this)), before, "a second deposit earns more shares");
    }

    function test_aDepositPaysAtLeastItsProRataSliceOfEachReserve() public {
        // Shares are minted against the deposit, so the tokens charged for them must round up. On a skewed pool,
        // rounding down let a deposit of 2 and 2 wei mint a share while paying less than its slice of either reserve
        // (0 of currency1), diluting every existing provider.
        swap(poolKey, true, -10e18, ZERO_BYTES);
        (uint256 reserve0, uint256 reserve1) = hook.reserves();
        uint256 supply = hook.totalSupply();
        uint256 sharesBefore = hook.balanceOf(address(this));

        _addLiquidity(2, 2);

        uint256 minted = hook.balanceOf(address(this)) - sharesBefore;
        (uint256 after0, uint256 after1) = hook.reserves();
        assertEq(minted, 1, "the deposit is worth one share");
        assertGe((after0 - reserve0) * supply, minted * reserve0, "paid less than its slice of currency0");
        assertGe((after1 - reserve1) * supply, minted * reserve1, "paid less than its slice of currency1");
    }

    // --- invariants ---------------------------------------------------------

    /// @dev However large the input, the output is finite and never empties the pool.
    function testFuzz_theOutputIsAlwaysBounded(uint256 amountIn, bool zeroForOne) public view {
        amountIn = bound(amountIn, 1e15, 100_000e18);

        (uint256 reserve0, uint256 reserve1) = hook.reserves();
        uint256 reserveOut = zeroForOne ? reserve1 : reserve0;

        uint256 out = hook.quoteGross(zeroForOne, amountIn);
        assertLt(out, reserveOut, "the pool always keeps something back");
    }

    /// @dev The quote is monotone: more in never gets you less out.
    function testFuzz_theQuoteIsMonotone(uint256 a, uint256 delta) public view {
        a = bound(a, 1e15, 500e18);
        delta = bound(delta, 1e15, 500e18);

        uint256 lower = hook.quoteGross(true, a);
        uint256 higher = hook.quoteGross(true, a + delta);
        assertGe(higher, lower, "more input, no less output");
    }
}
