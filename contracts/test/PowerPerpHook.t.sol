// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.26;

import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {CustomRevert} from "@uniswap/v4-core/src/libraries/CustomRevert.sol";
import {UD60x18, ud} from "@prb/math/UD60x18.sol";
import {BaseCustomAccounting} from "uniswap-hooks/base/BaseCustomAccounting.sol";

import {PowerPerpHook} from "src/hooks/PowerPerpHook.sol";
import {ForgeTest} from "./utils/ForgeTest.sol";

contract PowerPerpHookTest is ForgeTest {
    PowerPerpHook internal balanced; // 50/50, the ordinary constant-product pool
    PowerPerpHook internal heavy; // 80/20, a provider who wants most of currency0's move

    PoolKey internal balancedKey;
    PoolKey internal heavyKey;

    uint160 internal constant FLAGS = uint160(
        Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG
            | Hooks.BEFORE_SWAP_FLAG | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG
    );
    uint256 internal constant FEE_BPS = 30;

    function setUp() public {
        setUpForge();

        balanced = PowerPerpHook(
            deployHookToNamespace(
                "src/hooks/PowerPerpHook.sol:PowerPerpHook",
                FLAGS,
                abi.encode(address(manager), 5_000, FEE_BPS, "Balanced LP", "BAL-LP"),
                0x4444
            )
        );
        heavy = PowerPerpHook(
            deployHookToNamespace(
                "src/hooks/PowerPerpHook.sol:PowerPerpHook",
                FLAGS,
                abi.encode(address(manager), 8_000, FEE_BPS, "Heavy LP", "HVY-LP"),
                0x5555
            )
        );

        balancedKey = PoolKey(currency0, currency1, 0, 60, IHooks(address(balanced)));
        heavyKey = PoolKey(currency0, currency1, 0, 120, IHooks(address(heavy)));
        manager.initialize(balancedKey, SQRT_PRICE_1_1);
        manager.initialize(heavyKey, SQRT_PRICE_1_1);

        for (uint256 i = 0; i < 2; i++) {
            PowerPerpHook hook = i == 0 ? balanced : heavy;
            IERC20(Currency.unwrap(currency0)).approve(address(hook), type(uint256).max);
            IERC20(Currency.unwrap(currency1)).approve(address(hook), type(uint256).max);
            hook.addLiquidity(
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
    }

    function test_metadata() public view {
        assertMetadata(address(balanced), "PowerPerp");
    }

    function test_theWeightMustLeaveBothSidesAShare() public {
        // Deployed to a flag-valid address, because BaseHook checks the address before the constructor body runs
        // and a plain `new` would fail on that instead of on the weight.
        vm.expectRevert(PowerPerpHook.InvalidWeight.selector);
        deployHookToNamespace(
            "src/hooks/PowerPerpHook.sol:PowerPerpHook",
            FLAGS,
            abi.encode(address(manager), 500, FEE_BPS, "x", "X"),
            0x7777
        );

        vm.expectRevert(PowerPerpHook.InvalidWeight.selector);
        deployHookToNamespace(
            "src/hooks/PowerPerpHook.sol:PowerPerpHook",
            FLAGS,
            abi.encode(address(manager), 9_500, FEE_BPS, "x", "X"),
            0x8888
        );
    }

    function test_aBalancedPoolIsTheConstantProductPool() public view {
        // With equal weights and equal reserves the invariant is just the reserve, and the spot price is 1.
        assertApproxEqRel(balanced.invariant(), 100e18, 1e12, "x^0.5 * y^0.5 with x = y = 100 is 100");
        assertApproxEqRel(balanced.spotPrice(), 1e18, 1e12, "equal weights and reserves means a price of one");
    }

    function test_aWeightedPoolQuotesADifferentPrice() public view {
        // 80/20 with equal reserves: the pool wants far more currency0 than it holds relative to its weight, so
        // currency0 is priced above one.
        assertApproxEqRel(heavy.spotPrice(), 4e18, 1e12, "an 80/20 pool with equal reserves prices currency0 at 4");
    }

    function test_theInvariantIsPreservedAcrossASwap() public {
        // The fee makes the invariant grow, never shrink: that growth is exactly what pays the providers.
        uint256 before = heavy.invariant();
        swap(heavyKey, true, -1e18, ZERO_BYTES);
        uint256 afterSwap = heavy.invariant();
        assertGe(afterSwap, before, "a swap must never reduce the invariant");
        assertApproxEqRel(afterSwap, before, 1e15, "and must not move it much beyond the fee");
    }

    function test_theWeightSetsThePriceTheProviderQuotesAt() public view {
        // An 80/20 pool holding equal reserves is under-weight currency0 relative to what it wants, so it prices
        // currency0 above the balanced pool and pays more currency1 for the same sale. That is the weight doing its
        // job: the provider is quoting a different market, not the same market at a worse price.
        uint256 balancedOut = balanced.quote(true, true, 10e18);
        uint256 heavyOut = heavy.quote(true, true, 10e18);
        assertGt(heavyOut, balancedOut, "the pool that prices currency0 higher should pay more for it");

        // And the quotes line up with the spot prices the two pools publish.
        assertGt(heavy.spotPrice(), balanced.spotPrice());
    }

    function test_aRealRoundTripLosesMoney() public {
        // Comparing two quotes taken at the same reserves is not a round trip: no trader can execute both, because
        // the first one moves the reserves. The property that matters is the executed one, so execute it.
        uint256 start0 = IERC20(Currency.unwrap(currency0)).balanceOf(address(this));

        BalanceDelta out = swap(balancedKey, true, -1e18, ZERO_BYTES);
        uint256 received1 = uint256(uint128(out.amount1()));
        swap(balancedKey, false, -int256(received1), ZERO_BYTES);

        uint256 end0 = IERC20(Currency.unwrap(currency0)).balanceOf(address(this));
        assertLt(end0, start0, "selling and buying straight back must cost the trader the fee");
    }

    function test_theQuoteRoundsAgainstTheTraderOnExactOutput() public view {
        // An exact-output quote must never round down: the pool would hand over the full output having been paid
        // less than the curve requires.
        uint256 wanted = 1e18 + 1;
        uint256 gross = balanced.quoteGross(true, false, wanted);
        uint256 net = balanced.quote(true, false, wanted);
        assertGt(net, gross, "the fee is added on an exact-output swap");
        assertGe(net - gross, (gross * FEE_BPS) / 10_000, "and rounded up, never down");
    }

    function test_swapPaysExactlyTheQuote() public {
        uint256 quoted = balanced.quote(true, true, 1e18);
        BalanceDelta delta = swap(balancedKey, true, -1e18, ZERO_BYTES);
        assertEq(delta.amount0(), -1e18, "input is what was specified");
        assertEq(uint256(uint128(delta.amount1())), quoted, "output is exactly what was quoted");
    }

    function test_theFeeStaysInTheReserves() public {
        uint256 gross = balanced.quoteGross(true, true, 1e18);
        uint256 expectedFee = (gross * FEE_BPS) / 10_000;

        (uint256 before0, uint256 before1) = balanced.reserves();
        swap(balancedKey, true, -1e18, ZERO_BYTES);
        (uint256 after0, uint256 after1) = balanced.reserves();

        assertEq(after0, before0 + 1e18, "the input joined the reserves");
        assertEq(before1 - after1, gross - expectedFee, "only the net output left");
    }

    function test_buyingMoreThanTheReservesReverts() public {
        vm.expectRevert(PowerPerpHook.InsufficientReserves.selector);
        balanced.quote(true, false, 200e18);
    }

    function test_sellingIntoAnEmptyPoolReverts() public {
        PowerPerpHook empty = PowerPerpHook(
            deployHookToNamespace(
                "src/hooks/PowerPerpHook.sol:PowerPerpHook",
                FLAGS,
                abi.encode(address(manager), 5_000, FEE_BPS, "Empty", "MT"),
                0x6666
            )
        );
        PoolKey memory emptyKey = PoolKey(currency0, currency1, 0, 200, IHooks(address(empty)));
        manager.initialize(emptyKey, SQRT_PRICE_1_1);

        vm.expectRevert(PowerPerpHook.NoLiquidity.selector);
        empty.quote(true, true, 1e18);
    }

    function testFuzz_sellingAlwaysMovesThePriceAgainstTheSeller(uint96 size) public {
        uint256 amount = bound(size, 1e15, 20e18);
        uint256 priceBefore = balanced.spotPrice();
        swap(balancedKey, true, -int256(amount), ZERO_BYTES);
        assertLt(balanced.spotPrice(), priceBefore, "selling currency0 must make currency0 cheaper");
    }

    function testFuzz_quotesAreMonotoneInSize(uint96 a, uint96 b) public view {
        uint256 small = bound(a, 1e15, 5e18);
        uint256 large = bound(b, small, 20e18);
        assertGe(balanced.quote(true, true, large), balanced.quote(true, true, small), "more in, no less out");
    }

    /// @dev The provider's value, in currency1, is the reserves marked at the pool's own spot price.
    function _valueInCurrency1(PowerPerpHook hook) private view returns (uint256) {
        (uint256 reserve0, uint256 reserve1) = hook.reserves();
        return (reserve0 * hook.spotPrice()) / 1e18 + reserve1;
    }

    function test_theWeightIsTheProvidersExposureToCurrency0() public {
        // A provider's value, measured in currency1, moves with price^w. Selling currency1 into the pool pushes the
        // price of currency0 up; the 80% pool must follow that move by a power of 0.8, the 50% pool by 0.5.
        uint256 balancedValueBefore = _valueInCurrency1(balanced);
        uint256 heavyValueBefore = _valueInCurrency1(heavy);
        uint256 balancedPriceBefore = balanced.spotPrice();
        uint256 heavyPriceBefore = heavy.spotPrice();

        swap(balancedKey, false, -20e18, ZERO_BYTES);
        swap(heavyKey, false, -20e18, ZERO_BYTES);

        uint256 balancedMove = (balanced.spotPrice() * 1e18) / balancedPriceBefore;
        uint256 heavyMove = (heavy.spotPrice() * 1e18) / heavyPriceBefore;
        assertGt(balancedMove, 1.2e18, "the trade must move the price enough to measure");
        assertGt(heavyMove, 1.2e18, "the trade must move the price enough to measure");

        uint256 balancedExpected = ud(balancedMove).pow(ud(0.5e18)).unwrap();
        uint256 heavyExpected = ud(heavyMove).pow(ud(0.8e18)).unwrap();
        // The 0.3% fee stays in the reserves, so the measured value sits a few hundredths of a percent above the
        // fee-free curve.
        assertApproxEqRel((_valueInCurrency1(balanced) * 1e18) / balancedValueBefore, balancedExpected, 0.003e18);
        assertApproxEqRel((_valueInCurrency1(heavy) * 1e18) / heavyValueBefore, heavyExpected, 0.003e18);
    }

    function test_oneHookServesOnePool() public {
        PoolKey memory second = PoolKey(currency0, currency1, 0, 180, IHooks(address(balanced)));
        vm.expectRevert(
            abi.encodeWithSelector(
                CustomRevert.WrappedError.selector,
                address(balanced),
                IHooks.beforeInitialize.selector,
                abi.encodeWithSelector(BaseCustomAccounting.AlreadyInitialized.selector),
                abi.encodeWithSelector(Hooks.HookCallFailed.selector)
            )
        );
        manager.initialize(second, SQRT_PRICE_1_1);
    }

    function test_liquidityCannotBeAddedThroughThePoolManager() public {
        vm.expectRevert(
            abi.encodeWithSelector(
                CustomRevert.WrappedError.selector,
                address(balanced),
                IHooks.beforeAddLiquidity.selector,
                abi.encodeWithSelector(BaseCustomAccounting.LiquidityOnlyViaHook.selector),
                abi.encodeWithSelector(Hooks.HookCallFailed.selector)
            )
        );
        modifyLiquidityRouter.modifyLiquidity(
            balancedKey, ModifyLiquidityParams(-60, 60, 1e18, bytes32(0)), ZERO_BYTES
        );
    }

    function test_sharesGoToTheCallerOfAddLiquidity() public view {
        assertGt(balanced.balanceOf(address(this)), 0, "the depositor holds the shares");
        assertEq(balanced.balanceOf(address(balanced)), 1_000, "1000 shares are locked in the hook for good");
    }

    function test_theKeysOwnFeeFieldIsNeverCharged() public {
        PowerPerpHook priced = PowerPerpHook(
            deployHookToNamespace(
                "src/hooks/PowerPerpHook.sol:PowerPerpHook",
                FLAGS,
                abi.encode(address(manager), 5_000, FEE_BPS, "Priced LP", "PRC-LP"),
                0x7777
            )
        );
        PoolKey memory pricedKey = PoolKey(currency0, currency1, 3_000, 60, IHooks(address(priced)));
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
        assertEq(uint256(uint128(delta.amount1())), quoted, "a 0.30% key fee changes nothing: only swapFeeBps applies");
    }

    function testFuzz_anExecutedRoundTripOnAHeavyPoolNeverPaysTheTrader(uint96 size, bool zeroForOne) public {
        // Sell an amount into the 80/20 pool, then buy exactly that amount back: the trader must end with no more of
        // either currency, however small the trade. Dust is where the power function's own error can pay.
        uint256 amount = bound(size, 1, 20e18);
        IERC20 tin = IERC20(Currency.unwrap(zeroForOne ? currency0 : currency1));
        IERC20 tout = IERC20(Currency.unwrap(zeroForOne ? currency1 : currency0));
        uint256 startIn = tin.balanceOf(address(this));
        uint256 startOut = tout.balanceOf(address(this));
        swap(heavyKey, zeroForOne, -int256(amount), ZERO_BYTES);
        swap(heavyKey, !zeroForOne, int256(amount), ZERO_BYTES);
        assertEq(tin.balanceOf(address(this)), startIn, "the input currency came back exactly");
        assertLe(tout.balanceOf(address(this)), startOut, "the round trip paid the trader");
    }

    function test_aLaterDepositPaysAtLeastItsProRataShareOfBothReserves() public {
        // Rounding a deposit down hands the depositor a fraction of a unit per side from everyone already in. Tiny
        // per deposit, but the direction is wrong, so the amounts taken are rounded up instead.
        swap(heavyKey, true, -3e18, ZERO_BYTES);
        (uint256 r0, uint256 r1) = heavy.reserves();
        uint256 supply = heavy.totalSupply();
        uint256 before0 = IERC20(Currency.unwrap(currency0)).balanceOf(address(this));
        uint256 before1 = IERC20(Currency.unwrap(currency1)).balanceOf(address(this));
        uint256 sharesBefore = heavy.balanceOf(address(this));

        heavy.addLiquidity(
            BaseCustomAccounting.AddLiquidityParams({
                amount0Desired: 1e12,
                amount1Desired: 1e12,
                amount0Min: 0,
                amount1Min: 0,
                deadline: block.timestamp + 1,
                tickLower: 0,
                tickUpper: 0,
                userInputSalt: bytes32(0)
            })
        );

        uint256 minted = heavy.balanceOf(address(this)) - sharesBefore;
        uint256 paid0 = before0 - IERC20(Currency.unwrap(currency0)).balanceOf(address(this));
        uint256 paid1 = before1 - IERC20(Currency.unwrap(currency1)).balanceOf(address(this));
        assertGt(minted, 0, "the deposit minted shares");
        assertGe(paid0 * supply, minted * r0, "paid less currency0 than the shares are worth");
        assertGe(paid1 * supply, minted * r1, "paid less currency1 than the shares are worth");
    }
}
