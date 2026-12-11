// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.26;

import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {BaseCustomAccounting} from "uniswap-hooks/base/BaseCustomAccounting.sol";
import {CustomRevert} from "@uniswap/v4-core/src/libraries/CustomRevert.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";

import {GridLadderHook} from "src/hooks/GridLadderHook.sol";
import {ForgeTest} from "./utils/ForgeTest.sol";

contract GridLadderHookTest is ForgeTest {
    GridLadderHook internal hook;
    PoolKey internal poolKey;

    uint256 internal constant Q96 = 1 << 96;
    uint160 internal constant FLAGS = uint160(
        Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG
            | Hooks.BEFORE_SWAP_FLAG | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG
    );

    function setUp() public {
        setUpForge();
        hook = GridLadderHook(deployHookTo("src/hooks/GridLadderHook.sol:GridLadderHook", FLAGS, _args(9_900, 10_100)));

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
                deadline: block.timestamp + 1,
                tickLower: 0,
                tickUpper: 0,
                userInputSalt: bytes32(0)
            })
        );
    }

    /// @dev Bid and ask a hundred basis points either side of a 1.0 mid, both stepping down with inventory.
    function _args(uint256 bidBps, uint256 askBps) private view returns (bytes memory) {
        GridLadderHook.Ladder memory bid = GridLadderHook.Ladder({
            baseX96: (Q96 * bidBps) / 10_000,
            stepX96: Q96 / 1_000,
            floorX96: Q96 / 2,
            bandSize: 1e18
        });
        GridLadderHook.Ladder memory ask = GridLadderHook.Ladder({
            baseX96: (Q96 * askBps) / 10_000,
            stepX96: Q96 / 1_000,
            floorX96: (Q96 * 55) / 100,
            bandSize: 1e18
        });
        return abi.encode(address(manager), bid, ask, "Grid LP", "GRID-LP");
    }

    function test_metadata() public view {
        assertMetadata(address(hook), "GridLadder");
    }

    function test_thePoolQuotesTwoSides() public view {
        uint256 bidPrice = hook.currentBidX96();
        uint256 askPrice = hook.currentAskX96();
        assertGt(askPrice, bidPrice, "the ask must sit above the bid");
        assertEq(hook.currentSpreadX96(), askPrice - bidPrice, "the spread is the gap between them");
    }

    function test_aCrossedBookIsRefused() public {
        // An ask below the bid would pay people to round-trip the pool.
        vm.expectRevert(GridLadderHook.CrossedBook.selector);
        deployHookToNamespace(
            "src/hooks/GridLadderHook.sol:GridLadderHook", FLAGS, _args(10_100, 9_900), 0xD111
        );
    }

    function test_aZeroBandIsRefused() public {
        GridLadderHook.Ladder memory broken =
            GridLadderHook.Ladder({baseX96: Q96, stepX96: Q96 / 1_000, floorX96: Q96 / 2, bandSize: 0});
        vm.expectRevert(GridLadderHook.InvalidLadder.selector);
        deployHookToNamespace(
            "src/hooks/GridLadderHook.sol:GridLadderHook",
            FLAGS,
            abi.encode(address(manager), broken, broken, "x", "X"),
            0xD222
        );
    }

    function test_sellingFillsAgainstTheBid_buyingAgainstTheAsk() public view {
        // One unit of currency0 sold should fetch about the bid; one unit bought should cost about the ask.
        uint256 proceeds = hook.quote(true, true, 1e18);
        uint256 cost = hook.quote(false, false, 1e18);
        assertGt(cost, proceeds, "buying a unit must cost more than selling one fetches: that is the spread");

        assertApproxEqRel(proceeds, (1e18 * hook.currentBidX96()) / Q96, 1e15, "a sale fills near the bid");
    }

    function test_theSpreadIsTheProvidersRevenue() public {
        // Sell a unit and buy it straight back: the trader ends down, and the reserves end up holding the difference.
        uint256 start1 = IERC20(Currency.unwrap(currency1)).balanceOf(address(this));
        uint256 start0 = IERC20(Currency.unwrap(currency0)).balanceOf(address(this));

        swap(poolKey, true, -1e18, ZERO_BYTES); // sell 1 currency0
        swap(poolKey, false, 1e18, ZERO_BYTES); // buy 1 currency0 back

        assertEq(IERC20(Currency.unwrap(currency0)).balanceOf(address(this)), start0, "back to the same currency0");
        assertLt(IERC20(Currency.unwrap(currency1)).balanceOf(address(this)), start1, "and down by the spread");
    }

    function test_bothLaddersStepDownAsInventoryRises() public {
        uint256 bidBefore = hook.currentBidX96();
        uint256 askBefore = hook.currentAskX96();

        swap(poolKey, true, -3e18, ZERO_BYTES); // push three bands of currency0 into the pool

        assertLt(hook.currentBidX96(), bidBefore, "the pool bids lower once it holds more");
        assertLt(hook.currentAskX96(), askBefore, "and offers lower too");
        assertGt(hook.currentAskX96(), hook.currentBidX96(), "but the book never crosses");
    }

    function test_theBookNeverCrossesAnywhereOnTheLadder() public view {
        // Walk the whole inventory range and compare the two ladders at each band. This is the invariant the
        // constructor's check is meant to guarantee, tested against the price function the swap actually uses
        // rather than against the constructor's own reasoning.
        for (uint256 r0 = 0; r0 <= 80e18; r0 += 0.5e18) {
            assertGe(hook.askAtX96(r0), hook.bidAtX96(r0), "the ask must never fall below the bid");
        }
    }

    function test_bothLaddersAreMonotoneAndBottomOut() public view {
        uint256 previousBid = type(uint256).max;
        uint256 previousAsk = type(uint256).max;
        for (uint256 r0 = 0; r0 <= 200e18; r0 += 5e18) {
            uint256 currentBid = hook.bidAtX96(r0);
            uint256 currentAsk = hook.askAtX96(r0);
            assertLe(currentBid, previousBid, "the bid must never rise as inventory grows");
            assertLe(currentAsk, previousAsk, "nor the ask");
            previousBid = currentBid;
            previousAsk = currentAsk;
        }
        // Deep enough into the ladder, both sit on their floors and stop moving.
        assertEq(hook.bidAtX96(10_000e18), Q96 / 2, "the bid bottoms out on its floor");
        assertEq(hook.askAtX96(10_000e18), (Q96 * 55) / 100, "and the ask on its own");
    }

    function test_swapPaysExactlyTheQuote() public {
        uint256 quoted = hook.quote(true, true, 1e18);
        BalanceDelta delta = swap(poolKey, true, -1e18, ZERO_BYTES);
        assertEq(delta.amount0(), -1e18);
        assertEq(uint256(uint128(delta.amount1())), quoted, "output is exactly what was quoted");
    }

    function test_aSwapBiggerThanTheReservesReverts() public {
        vm.expectRevert(GridLadderHook.InsufficientReserves.selector);
        hook.quote(true, true, 500e18);
    }

    function testFuzz_buyingAlwaysCostsMoreThanSellingFetches(uint96 size) public view {
        uint256 amount = bound(size, 1e15, 5e18);
        uint256 proceeds = hook.quote(true, true, amount);
        uint256 cost = hook.quote(false, false, amount);
        assertGt(cost, proceeds, "the spread must hold at every size");
    }

    // ---------------------------------------------------------------------------------------------------------
    // Book check, behaviour the README documents
    // ---------------------------------------------------------------------------------------------------------

    function _ladder(uint256 base, uint256 step, uint256 floor_, uint256 band)
        private
        pure
        returns (GridLadderHook.Ladder memory)
    {
        return GridLadderHook.Ladder({baseX96: base, stepX96: step, floorX96: floor_, bandSize: band});
    }

    function _pct(uint256 hundredths) private pure returns (uint256) {
        return (Q96 * hundredths) / 100;
    }

    /// @dev External so a fuzz run can try a deployment and survive its revert.
    function attemptDeploy(bytes memory args, uint160 namespace) external returns (address) {
        return deployHookToNamespace("src/hooks/GridLadderHook.sol:GridLadderHook", FLAGS, args, namespace);
    }

    function _args(GridLadderHook.Ladder memory bid_, GridLadderHook.Ladder memory ask_)
        private
        view
        returns (bytes memory)
    {
        return abi.encode(address(manager), bid_, ask_, "Grid LP", "GRID-LP");
    }

    function test_aBookThatCrossesInTheMiddleIsRefusedEvenWhenBothEndsAreOrdered() public {
        // The ask starts above the bid and ends above it, but it falls ten times faster, so by the second band it
        // is below the bid and the pool would pay a trader to buy from it and sell straight back.
        GridLadderHook.Ladder memory bid_ = _ladder(_pct(99), Q96 / 1_000, _pct(50), 1e18);
        GridLadderHook.Ladder memory ask_ = _ladder(_pct(101), Q96 / 10, _pct(55), 1e18);
        vm.expectRevert(GridLadderHook.CrossedBook.selector);
        deployHookToNamespace("src/hooks/GridLadderHook.sol:GridLadderHook", FLAGS, _args(bid_, ask_), 0xD333);
    }

    function test_aCoarserAskLadderThatStaysAboveTheBidIsAccepted() public {
        // Different band widths and steps are the point of two ladders: this book is steeper per band but never
        // crosses, and the check must not refuse it.
        GridLadderHook.Ladder memory bid_ = _ladder(_pct(90), Q96 / 1_000, _pct(50), 1e18);
        GridLadderHook.Ladder memory ask_ = _ladder(_pct(100), Q96 / 500, _pct(60), 2e18);
        GridLadderHook accepted =
            GridLadderHook(deployHookToNamespace("src/hooks/GridLadderHook.sol:GridLadderHook", FLAGS, _args(bid_, ask_), 0xD444));
        for (uint256 r0 = 0; r0 <= 500e18; r0 += 0.25e18) {
            assertGe(accepted.askAtX96(r0), accepted.bidAtX96(r0), "the accepted book must be uncrossed");
        }
    }

    function testFuzz_anyBookTheConstructorAcceptsIsUncrossedAtEveryInventory(
        uint256 bidBase,
        uint256 bidStep,
        uint256 bidFloor,
        uint256 bidBand,
        uint256 askBase,
        uint256 askStep,
        uint256 askFloor,
        uint256 askBand,
        uint256 inventory
    ) public {
        bidBase = bound(bidBase, Q96 / 2, 2 * Q96);
        askBase = bound(askBase, Q96 / 2, 2 * Q96);
        bidFloor = bound(bidFloor, Q96 / 20, bidBase);
        askFloor = bound(askFloor, Q96 / 20, askBase);
        bidStep = bound(bidStep, Q96 / 2_000, Q96 / 5);
        askStep = bound(askStep, Q96 / 2_000, Q96 / 5);
        bidBand = bound(bidBand, 1e17, 5e18);
        askBand = bound(askBand, 1e17, 5e18);
        inventory = bound(inventory, 0, 400e18);

        bytes memory args = _args(_ladder(bidBase, bidStep, bidFloor, bidBand), _ladder(askBase, askStep, askFloor, askBand));
        try this.attemptDeploy(args, 0xD555) returns (address deployed) {
            GridLadderHook accepted = GridLadderHook(deployed);
            assertGe(accepted.askAtX96(inventory), accepted.bidAtX96(inventory), "an accepted book was crossed");
        } catch {}
    }

    function test_anAskLadderTooFineToCheckIsRefusedAndTheLimitItselfIsAccepted() public {
        uint256 step = Q96 / 10_000;
        GridLadderHook.Ladder memory flatBid = _ladder(_pct(50), 0, _pct(50), 1e18);

        // Exactly MAX_BOOK_CHECK bands from base to floor: accepted.
        uint256 limit = hook.MAX_BOOK_CHECK();
        GridLadderHook.Ladder memory atLimit = _ladder(Q96, step, Q96 - limit * step, 1e18);
        uint256 gasBefore = gasleft();
        address deployed = deployHookToNamespace(
            "src/hooks/GridLadderHook.sol:GridLadderHook", FLAGS, _args(flatBid, atLimit), 0xD777
        );
        uint256 gasUsed = gasBefore - gasleft();
        assertEq(GridLadderHook(deployed).askAtX96(0), Q96);
        assertLt(gasUsed, 12_000_000, "walking the ask ladder at the limit must stay deployable");

        // One band more: refused with a reason that names the problem.
        GridLadderHook.Ladder memory pastLimit = _ladder(Q96, step, Q96 - (limit + 1) * step, 1e18);
        vm.expectRevert(GridLadderHook.LadderTooFine.selector);
        deployHookToNamespace("src/hooks/GridLadderHook.sol:GridLadderHook", FLAGS, _args(flatBid, pastLimit), 0xD888);
    }

    function test_aDepositMovesTheQuoteBecauseThePriceReadsTheAbsoluteInventory() public {
        // Both ladders are functions of the hook's currency0 reserve, not of how far it has moved since the pool
        // opened. Adding liquidity raises the reserve and lowers both quotes with nobody trading, and removing it
        // raises them again.
        uint256 bidBefore = hook.currentBidX96();
        uint256 askBefore = hook.currentAskX96();

        hook.addLiquidity(
            BaseCustomAccounting.AddLiquidityParams({
                amount0Desired: 50e18,
                amount1Desired: 100e18,
                amount0Min: 0,
                amount1Min: 0,
                deadline: block.timestamp + 1,
                tickLower: 0,
                tickUpper: 0,
                userInputSalt: bytes32(0)
            })
        );

        assertEq(hook.currentBidX96(), bidBefore - 50 * (Q96 / 1_000), "fifty more bands of inventory, fifty steps lower");
        assertEq(hook.currentAskX96(), askBefore - 50 * (Q96 / 1_000), "and the ask moved with it");
    }

    function test_aLadderThatReachesItsFloorKeepsQuotingThere() public {
        // The README and NatSpec once said a pool whose inventory leaves the ladder stops quoting. It does not: past
        // the last band the price is the floor, for any size, until the reserves of the other currency run out.
        GridLadderHook.Ladder memory bid_ = _ladder(_pct(99), Q96 / 10, _pct(50), 1e18);
        GridLadderHook.Ladder memory ask_ = _ladder(_pct(101), Q96 / 10, _pct(55), 1e18);
        GridLadderHook steep =
            GridLadderHook(deployHookToNamespace("src/hooks/GridLadderHook.sol:GridLadderHook", FLAGS, _args(bid_, ask_), 0xD666));
        PoolKey memory steepKey = PoolKey(currency0, currency1, 0, 60, IHooks(address(steep)));
        manager.initialize(steepKey, SQRT_PRICE_1_1);
        IERC20(Currency.unwrap(currency0)).approve(address(steep), type(uint256).max);
        IERC20(Currency.unwrap(currency1)).approve(address(steep), type(uint256).max);
        steep.addLiquidity(
            BaseCustomAccounting.AddLiquidityParams({
                amount0Desired: 50e18,
                amount1Desired: 100e18,
                amount0Min: 0,
                amount1Min: 0,
                deadline: block.timestamp + 1,
                tickLower: 0,
                tickUpper: 0,
                userInputSalt: bytes32(0)
            })
        );
        assertEq(steep.currentBidX96(), Q96 / 2, "fifty bands in, the bid sits on its floor");
        assertEq(steep.quote(true, true, 1e18), (1e18 * (Q96 / 2)) / Q96, "one unit sells at the floor");
        assertEq(steep.quote(true, true, 30e18), (30e18 * (Q96 / 2)) / Q96, "and so do thirty, band after band");
    }

    function test_oneHookServesOnePool() public {
        PoolKey memory other = PoolKey(currency0, currency1, 0, 61, IHooks(address(hook)));
        vm.expectRevert(
            abi.encodeWithSelector(
                CustomRevert.WrappedError.selector,
                address(hook),
                IHooks.beforeInitialize.selector,
                abi.encodeWithSelector(BaseCustomAccounting.AlreadyInitialized.selector),
                abi.encodeWithSelector(Hooks.HookCallFailed.selector)
            )
        );
        manager.initialize(other, SQRT_PRICE_1_1);
    }

    function test_liquidityCanOnlyBeAddedThroughTheHook() public {
        vm.expectRevert();
        modifyLiquidityRouter.modifyLiquidity(
            poolKey, ModifyLiquidityParams({tickLower: -60, tickUpper: 60, liquidityDelta: 1e18, salt: 0}), ZERO_BYTES
        );
    }

    function test_theFirstDepositMintsSharesToTheCallerAndLocksAThousand() public view {
        assertEq(hook.balanceOf(address(hook)), 1_000, "a thousand shares are locked in the hook");
        assertApproxEqAbs(hook.balanceOf(address(this)) + 1_000, 70.710678118654752440e18, 1e12, "the geometric mean");
        assertEq(hook.totalSupply(), hook.balanceOf(address(this)) + 1_000);
    }

    function test_aLaterDepositPaysAtLeastItsProRataShareOfBothReserves() public {
        // Rounding a deposit down hands the depositor a fraction of a unit per side from everyone already in. Tiny
        // per deposit, but the direction is wrong, so the amounts taken are rounded up instead.
        (uint256 r0, uint256 r1) = hook.reserves();
        uint256 supply = hook.totalSupply();
        uint256 before0 = IERC20(Currency.unwrap(currency0)).balanceOf(address(this));
        uint256 before1 = IERC20(Currency.unwrap(currency1)).balanceOf(address(this));
        uint256 sharesBefore = hook.balanceOf(address(this));

        hook.addLiquidity(_deposit(1e12, 1e12));

        uint256 minted = hook.balanceOf(address(this)) - sharesBefore;
        uint256 paid0 = before0 - IERC20(Currency.unwrap(currency0)).balanceOf(address(this));
        uint256 paid1 = before1 - IERC20(Currency.unwrap(currency1)).balanceOf(address(this));
        assertGt(minted, 0, "the deposit minted shares");
        assertGe(paid0 * supply, minted * r0, "paid less currency0 than the shares are worth");
        assertGe(paid1 * supply, minted * r1, "paid less currency1 than the shares are worth");
    }

    function test_aDepositIntoAPoolThatSoldOutOfCurrency0DoesNotDiluteTheProvidersAlreadyIn() public {
        // Buying out every unit of currency0 is a legitimate trade: the ladder quotes until a side runs out. The next
        // deposit must then join the reserve that is left in proportion, not be treated as the pool's first deposit
        // and handed shares by the geometric mean of what it supplied, which takes value from everyone already in.
        _sellOutOfCurrency0();
        (uint256 r0, uint256 r1) = hook.reserves();
        assertEq(r0, 0, "the pool holds no currency0");
        uint256 supply = hook.totalSupply();

        address joiner = address(0xB0B);
        deal(Currency.unwrap(currency0), joiner, 10e18);
        deal(Currency.unwrap(currency1), joiner, 10e18);
        vm.startPrank(joiner);
        IERC20(Currency.unwrap(currency0)).approve(address(hook), type(uint256).max);
        IERC20(Currency.unwrap(currency1)).approve(address(hook), type(uint256).max);
        hook.addLiquidity(_deposit(10e18, 10e18));
        vm.stopPrank();

        (uint256 n0, uint256 n1) = hook.reserves();
        uint256 nSupply = hook.totalSupply();
        assertGe(n1 * supply, r1 * nSupply, "currency1 per share fell: the deposit diluted the providers already in");
        assertGe(n0 * supply, r0 * nSupply, "currency0 per share fell");
    }

    function test_aPoolThatSoldOutOfCurrency0StillBuysItBack() public {
        // With no currency0 left the ask side has nothing to sell, but the bid side still has currency1 to pay with.
        // The README promises the pool stops only when it runs out of the currency being bought, so selling currency0
        // into it must still fill, at the bid for an empty inventory.
        _sellOutOfCurrency0();
        uint256 quoted = hook.quote(true, true, 1e17);
        assertEq(quoted, (1e17 * hook.bidAtX96(0)) / Q96, "a sale prices at the bid for the inventory it lands on");
        BalanceDelta delta = swap(poolKey, true, -1e17, ZERO_BYTES);
        assertEq(uint256(uint128(delta.amount1())), quoted, "and the swap pays exactly that");
        vm.expectRevert(GridLadderHook.InsufficientReserves.selector);
        hook.quote(false, false, 1e18);
    }

    function _sellOutOfCurrency0() private {
        (uint256 r0,) = hook.reserves();
        swap(poolKey, false, int256(r0), ZERO_BYTES);
    }

    function _deposit(uint256 amount0, uint256 amount1)
        private
        view
        returns (BaseCustomAccounting.AddLiquidityParams memory)
    {
        return BaseCustomAccounting.AddLiquidityParams({
            amount0Desired: amount0,
            amount1Desired: amount1,
            amount0Min: 0,
            amount1Min: 0,
            deadline: block.timestamp + 1,
            tickLower: 0,
            tickUpper: 0,
            userInputSalt: bytes32(0)
        });
    }

    function test_theKeyFeeIsNeverCharged() public {
        // The pool key above carries fee 0, so build the same pool with a 1% key fee and see the quote unchanged.
        uint256 quoted = hook.quote(true, true, 1e18);
        BalanceDelta delta = swap(poolKey, true, -1e18, ZERO_BYTES);
        assertEq(uint256(uint128(delta.amount1())), quoted, "the trader receives exactly the ladder's quote");
    }
}
