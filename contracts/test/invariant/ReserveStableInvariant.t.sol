// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {CustomRevert} from "@uniswap/v4-core/src/libraries/CustomRevert.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {BaseCustomAccounting} from "uniswap-hooks/base/BaseCustomAccounting.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {ReserveStableHook} from "src/hooks/ReserveStableHook.sol";
import {ForgeTest} from "../utils/ForgeTest.sol";

/**
 * @notice Drives the pool with random swaps (both directions, exact input and exact output) and random deposits and
 * withdrawals from several providers, and records what the invariants need to see.
 */
contract ReserveStableHandler is Test {
    ReserveStableHook public immutable hook;
    IPoolManager public immutable manager;
    PoolSwapTest public immutable router;
    PoolKey internal key;
    MockERC20 internal token0;
    MockERC20 internal token1;

    address[] internal providers;

    /// @dev Signed sum, in normalized units, of how much every successful swap moved the pool's total value.
    int256 public ghostSwapGain;
    /// @dev Set if any swap ever reverted because a rebate exceeded the fund. The design says this cannot happen.
    bool public ghostFundInsolvent;
    /// @dev Set if a swap that succeeded left its outgoing side below the floor.
    bool public ghostFloorBroken;
    uint256 public swaps;
    uint256 public rebatedSwaps;

    constructor(ReserveStableHook _hook, IPoolManager _manager, PoolSwapTest _router, PoolKey memory _key) {
        hook = _hook;
        manager = _manager;
        router = _router;
        key = _key;
        token0 = MockERC20(Currency.unwrap(_key.currency0));
        token1 = MockERC20(Currency.unwrap(_key.currency1));
        token0.approve(address(router), type(uint256).max);
        token1.approve(address(router), type(uint256).max);
        for (uint256 i = 0; i < 3; i++) {
            address lp = address(uint160(0xA11CE + i));
            providers.push(lp);
            vm.startPrank(lp);
            token0.approve(address(hook), type(uint256).max);
            token1.approve(address(hook), type(uint256).max);
            vm.stopPrank();
        }
    }

    function providerCount() external view returns (uint256) {
        return providers.length;
    }

    function provider(uint256 i) external view returns (address) {
        return providers[i];
    }

    function swap(bool zeroForOne, bool exactInput, uint256 amount) external {
        (uint256 n0, uint256 n1) = hook.normalizedReserves();
        uint256 outgoing = zeroForOne ? n1 : n0;
        amount = bound(amount, 1e9, outgoing);
        token0.mint(address(this), amount * 2);
        token1.mint(address(this), amount * 2);
        uint256 fundBefore = hook.stabilityFund();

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
            (uint256 m0, uint256 m1) = hook.normalizedReserves();
            ghostSwapGain += int256(m0 + m1) - int256(n0 + n1);
            uint256 remaining = zeroForOne ? m1 : m0;
            if (remaining < ((m0 + m1) * hook.minSideBps()) / 10_000) ghostFloorBroken = true;
            swaps++;
            if (hook.stabilityFund() < fundBefore) rebatedSwaps++;
        } catch (bytes memory reason) {
            if (_innerSelector(reason) == ReserveStableHook.FundInsolvent.selector) ghostFundInsolvent = true;
            // Any other revert is a refused trade (the floor, a dust amount), which is allowed.
        }
    }

    /// @dev The PoolManager wraps a hook's revert in WrappedError, so the hook's own selector is one level down.
    function _innerSelector(bytes memory reason) internal pure returns (bytes4 selector) {
        if (reason.length < 4) return bytes4(0);
        selector = bytes4(reason);
        if (selector == CustomRevert.WrappedError.selector) {
            bytes memory args = new bytes(reason.length - 4);
            for (uint256 i = 0; i < args.length; i++) {
                args[i] = reason[i + 4];
            }
            (,, bytes memory inner,) = abi.decode(args, (address, bytes4, bytes, bytes));
            selector = inner.length >= 4 ? bytes4(inner) : bytes4(0);
        }
    }

    function deposit(uint256 who, uint256 amount) external {
        address lp = providers[who % providers.length];
        amount = bound(amount, 1e12, 50e18);
        token0.mint(lp, amount);
        token1.mint(lp, amount);
        vm.prank(lp);
        try hook.addLiquidity(
            BaseCustomAccounting.AddLiquidityParams({
                amount0Desired: amount,
                amount1Desired: amount,
                amount0Min: 0,
                amount1Min: 0,
                deadline: block.timestamp + 1,
                tickLower: 0,
                tickUpper: 0,
                userInputSalt: bytes32(0)
            })
        ) {}
            catch {}
    }

    function withdraw(uint256 who, uint256 fraction) external {
        address lp = providers[who % providers.length];
        uint256 held = hook.balanceOf(lp);
        if (held == 0) return;
        uint256 shares = bound(fraction, 1, held);
        vm.prank(lp);
        try hook.removeLiquidity(
            BaseCustomAccounting.RemoveLiquidityParams({
                liquidity: shares,
                amount0Min: 0,
                amount1Min: 0,
                deadline: block.timestamp + 1,
                tickLower: 0,
                tickUpper: 0,
                userInputSalt: bytes32(0)
            })
        ) {}
            catch {}
    }
}

/**
 * @title ReserveStableInvariantTest
 * @notice Stateful fuzzing of the properties the hook's design rests on, across random sequences of swaps, deposits
 * and withdrawals:
 *
 *  1. The reserves the hook reports are ERC-6909 claims the PoolManager actually backs with tokens.
 *  2. The stability fund is backed: the value swaps have added to the pool is never less than the fund, so every
 *     rebate is paid out of spread the pool already collected, never out of providers' deposits.
 *  3. No rebate ever exceeds the fund (the FundInsolvent check never fires).
 *  4. No successful swap leaves its outgoing side below the configured floor.
 *  5. LP share supply is exactly the locked minimum plus what the providers hold.
 */
contract ReserveStableInvariantTest is ForgeTest {
    ReserveStableHook internal hook;
    PoolKey internal poolKey;
    ReserveStableHandler internal handler;

    uint256 internal constant FLAGS = uint256(
        Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG
            | Hooks.BEFORE_SWAP_FLAG | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG
    );

    function setUp() public {
        setUpForge();
        hook = ReserveStableHook(
            deployHookTo(
                "src/hooks/ReserveStableHook.sol:ReserveStableHook",
                uint160(FLAGS),
                abi.encode(address(manager), 1e18, 1e18, 4, 200, 196, 0.25e18, 500, "Reserve Stable LP", "RSTBL-LP")
            )
        );
        poolKey = PoolKey({
            currency0: currency0, currency1: currency1, fee: 0, tickSpacing: 60, hooks: IHooks(address(hook))
        });
        manager.initialize(poolKey, SQRT_PRICE_1_1);

        handler = new ReserveStableHandler(hook, manager, swapRouter, poolKey);

        // Seed through a handler provider, so every share outside the locked minimum belongs to someone it tracks.
        address seeder = handler.provider(0);
        MockERC20(Currency.unwrap(currency0)).mint(seeder, 100e18);
        MockERC20(Currency.unwrap(currency1)).mint(seeder, 100e18);
        vm.prank(seeder);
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

        targetContract(address(handler));
        bytes4[] memory selectors = new bytes4[](3);
        selectors[0] = ReserveStableHandler.swap.selector;
        selectors[1] = ReserveStableHandler.deposit.selector;
        selectors[2] = ReserveStableHandler.withdraw.selector;
        targetSelector(FuzzSelector({addr: address(handler), selectors: selectors}));
    }

    function invariant_reservesAreBackedByThePoolManager() public view {
        (uint256 r0, uint256 r1) = hook.reserves();
        assertGe(IERC20(Currency.unwrap(currency0)).balanceOf(address(manager)), r0, "currency0 claims unbacked");
        assertGe(IERC20(Currency.unwrap(currency1)).balanceOf(address(manager)), r1, "currency1 claims unbacked");
    }

    function invariant_theFundIsBackedBySpreadAlreadyCollected() public view {
        assertGe(handler.ghostSwapGain(), int256(hook.stabilityFund()), "fund exceeds value swaps added");
    }

    function invariant_noRebateEverExceedsTheFund() public view {
        assertFalse(handler.ghostFundInsolvent(), "a rebate exceeded the fund");
    }

    function invariant_noSwapBreaksTheFloor() public view {
        assertFalse(handler.ghostFloorBroken(), "a swap left a side below the floor");
    }

    /// @dev Guards against a vacuous pass: every run must have actually traded through the hook.
    function afterInvariant() public view {
        assertGt(handler.swaps(), 0, "no swap succeeded in this run");
    }

    function invariant_shareSupplyIsAccountedFor() public view {
        uint256 held = hook.balanceOf(address(hook));
        for (uint256 i = 0; i < handler.providerCount(); i++) {
            held += hook.balanceOf(handler.provider(i));
        }
        assertEq(hook.totalSupply(), held, "shares outside the locked minimum and the providers");
    }
}
