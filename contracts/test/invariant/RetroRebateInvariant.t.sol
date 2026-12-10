// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {RetroRebateHook} from "src/hooks/RetroRebateHook.sol";
import {ForgeTest} from "../utils/ForgeTest.sol";

/**
 * @notice Drives the hook with random swaps (named and unnamed, both directions, exact in and exact out), clock
 * advances and claims, including claims that must fail, and keeps its own ledger of every skim and every payout.
 */
contract RetroRebateHandler is Test {
    RetroRebateHook public immutable hook;
    IPoolManager public immutable manager;
    PoolSwapTest public immutable router;
    PoolKey internal key;
    MockERC20 internal token0;
    MockERC20 internal token1;

    address public constant SINK = address(0x5111C);
    address[] public accounts;
    uint256[] public epochs;
    mapping(uint256 => bool) internal seenEpoch;

    mapping(uint256 => uint256) public ghostPot0;
    mapping(uint256 => uint256) public ghostPot1;
    mapping(uint256 => mapping(address => uint256)) public ghostVolume;
    mapping(uint256 => uint256) public paid0;
    mapping(uint256 => uint256) public paid1;
    uint256 public totalPaid0;
    uint256 public totalPaid1;
    uint256 public totalSkim0;
    uint256 public totalSkim1;
    uint256 public swaps;
    uint256 public claims;

    /// @dev Each flag records a claim the hook paid although its rules say it must refuse it, or paid wrongly.
    bool public ghostOpenEpochPaid;
    bool public ghostDoubleClaimPaid;
    bool public ghostZeroVolumePaid;
    bool public ghostWrongPayout;

    constructor(RetroRebateHook _hook, IPoolManager _manager, PoolSwapTest _router, PoolKey memory _key) {
        hook = _hook;
        manager = _manager;
        router = _router;
        key = _key;
        token0 = MockERC20(Currency.unwrap(_key.currency0));
        token1 = MockERC20(Currency.unwrap(_key.currency1));
        token0.approve(address(router), type(uint256).max);
        token1.approve(address(router), type(uint256).max);
        for (uint256 i = 0; i < 3; i++) {
            accounts.push(address(uint160(0xACC0 + i)));
        }
        // A swap that names nobody is credited to the router, which then has a claim of its own.
        accounts.push(address(router));
    }

    function epochCount() external view returns (uint256) {
        return epochs.length;
    }

    function accountCount() external view returns (uint256) {
        return accounts.length;
    }

    function _held() internal view returns (uint256 h0, uint256 h1) {
        h0 = manager.balanceOf(address(hook), key.currency0.toId());
        h1 = manager.balanceOf(address(hook), key.currency1.toId());
    }

    function swap(uint256 who, bool named, bool zeroForOne, bool exactIn, uint256 size) external {
        uint256 amount = bound(size, 1e12, 1e17);
        token0.mint(address(this), amount * 3);
        token1.mint(address(this), amount * 3);
        address account = named ? accounts[who % 3] : address(router);
        bytes memory hookData = named ? abi.encode(account) : bytes("");

        uint256 epoch = hook.currentEpoch();
        (uint256 b0, uint256 b1) = _held();
        try router.swap(
            key,
            SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: exactIn ? -int256(amount) : int256(amount),
                sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            hookData
        ) {
            (uint256 a0, uint256 a1) = _held();
            uint256 g0 = a0 - b0;
            uint256 g1 = a1 - b1;
            if (!seenEpoch[epoch]) {
                seenEpoch[epoch] = true;
                epochs.push(epoch);
            }
            ghostPot0[epoch] += g0;
            ghostPot1[epoch] += g1;
            ghostVolume[epoch][account] += g0 + g1;
            totalSkim0 += g0;
            totalSkim1 += g1;
            swaps++;
        } catch {}
    }

    function claim(uint256 who, uint256 epochIndex, bool anyEpoch) external {
        address account = accounts[who % accounts.length];
        uint256 epoch;
        if (anyEpoch || epochs.length == 0) {
            // Includes the running epoch and epochs nobody traded in, which must pay nothing.
            epoch = hook.currentEpoch() - (epochIndex % 3);
        } else {
            epoch = epochs[epochIndex % epochs.length];
        }

        bool open = epoch >= hook.currentEpoch();
        bool already = hook.claimed(epoch, account);
        uint256 volume = hook.volumeOf(epoch, account);
        uint256 total = hook.totalVolume(epoch);
        uint256 expected0 = total == 0 ? 0 : (hook.pot0(epoch) * volume) / total;
        uint256 expected1 = total == 0 ? 0 : (hook.pot1(epoch) * volume) / total;

        uint256 s0 = token0.balanceOf(SINK);
        uint256 s1 = token1.balanceOf(SINK);
        vm.prank(account);
        try hook.claim(epoch, SINK) returns (uint256 r0, uint256 r1) {
            if (open) ghostOpenEpochPaid = true;
            if (already) ghostDoubleClaimPaid = true;
            if (volume == 0) ghostZeroVolumePaid = true;
            uint256 got0 = token0.balanceOf(SINK) - s0;
            uint256 got1 = token1.balanceOf(SINK) - s1;
            if (got0 != expected0 || got1 != expected1 || r0 != got0 || r1 != got1) ghostWrongPayout = true;
            paid0[epoch] += got0;
            paid1[epoch] += got1;
            totalPaid0 += got0;
            totalPaid1 += got1;
            claims++;
        } catch {}
    }

    function advance(uint256 secs) external {
        vm.warp(block.timestamp + bound(secs, 1, hook.epochLength()));
    }
}

/**
 * @title RetroRebateInvariantTest
 * @notice Stateful fuzzing of the rebate's accounting across random interleavings of swaps, clock advances and
 * claims:
 *
 *  Solvency: the hook's claims on the PoolManager are exactly every skim taken minus every rebate paid, so every
 *  epoch's pot is fully backed and nothing leaks in or out.
 *
 *  Attribution: each epoch's pot is exactly the skims taken while it ran, each account's volume is exactly the skim
 *  its swaps paid, and the per-account volumes sum to the epoch's total. Past epochs never change.
 *
 *  Claims: an epoch pays only once it has closed, only to accounts that traded in it, once per account, exactly its
 *  pro-rata share, and never more in total than its pot.
 */
contract RetroRebateInvariantTest is ForgeTest {
    RetroRebateHook internal hook;
    PoolKey internal poolKey;
    RetroRebateHandler internal handler;

    uint160 internal constant FLAGS =
        uint160(Hooks.AFTER_INITIALIZE_FLAG | Hooks.AFTER_SWAP_FLAG | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG);

    function setUp() public {
        setUpForge();
        vm.warp(1_800_000_000);
        hook = RetroRebateHook(
            deployHookTo(
                "src/hooks/RetroRebateHook.sol:RetroRebateHook",
                FLAGS,
                abi.encode(address(manager), uint24(5_000), uint32(1 days))
            )
        );
        poolKey = PoolKey(currency0, currency1, 3000, 60, IHooks(address(hook)));
        manager.initialize(poolKey, SQRT_PRICE_1_1);
        modifyLiquidityRouter.modifyLiquidity(
            poolKey, ModifyLiquidityParams(-12000, 12000, 1e21, bytes32(0)), ZERO_BYTES
        );

        handler = new RetroRebateHandler(hook, manager, swapRouter, poolKey);
        targetContract(address(handler));
    }

    function invariant_claimsAreBackedBySkimsLessPayouts() public view {
        assertEq(
            manager.balanceOf(address(hook), currency0.toId()),
            handler.totalSkim0() - handler.totalPaid0(),
            "currency0 held != skimmed - paid"
        );
        assertEq(
            manager.balanceOf(address(hook), currency1.toId()),
            handler.totalSkim1() - handler.totalPaid1(),
            "currency1 held != skimmed - paid"
        );
    }

    function invariant_potsAndVolumesMatchTheSkimsThatFundedThem() public view {
        uint256 n = handler.epochCount();
        uint256 m = handler.accountCount();
        for (uint256 i = 0; i < n; i++) {
            uint256 epoch = handler.epochs(i);
            assertEq(hook.pot0(epoch), handler.ghostPot0(epoch), "pot0 drifted from its skims");
            assertEq(hook.pot1(epoch), handler.ghostPot1(epoch), "pot1 drifted from its skims");
            uint256 sum;
            for (uint256 j = 0; j < m; j++) {
                address account = handler.accounts(j);
                uint256 volume = hook.volumeOf(epoch, account);
                assertEq(volume, handler.ghostVolume(epoch, account), "volume credited to the wrong account");
                sum += volume;
            }
            assertEq(sum, hook.totalVolume(epoch), "account volumes do not sum to the epoch total");
        }
    }

    function invariant_noEpochPaysOutMoreThanItsPot() public view {
        uint256 n = handler.epochCount();
        for (uint256 i = 0; i < n; i++) {
            uint256 epoch = handler.epochs(i);
            assertLe(handler.paid0(epoch), hook.pot0(epoch), "epoch overpaid in currency0");
            assertLe(handler.paid1(epoch), hook.pot1(epoch), "epoch overpaid in currency1");
        }
    }

    function invariant_claimsFollowTheRules() public view {
        assertFalse(handler.ghostOpenEpochPaid(), "the running epoch paid a claim");
        assertFalse(handler.ghostDoubleClaimPaid(), "an account claimed the same epoch twice");
        assertFalse(handler.ghostZeroVolumePaid(), "an account with no volume was paid");
        assertFalse(handler.ghostWrongPayout(), "a claim paid other than its pro-rata share");
    }

    /// @dev Guards against a vacuous pass: every run must have swapped for the ledger to mean anything.
    function afterInvariant() public view {
        assertGt(handler.swaps(), 0, "no swap succeeded in this run");
    }
}
