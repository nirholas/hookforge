// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {CommitRevealDarkHook} from "src/hooks/CommitRevealDarkHook.sol";
import {ForgeTest} from "../utils/ForgeTest.sol";

/**
 * @notice Drives the hook with random commitments, reveals, replays, uncommitted swaps, sweeps, distributions and
 * block advances, and keeps an independent ledger of every bond so the invariants can check the hook against it.
 */
contract CommitRevealDarkHandler is Test {
    CommitRevealDarkHook public immutable hook;
    PoolSwapTest public immutable router;
    PoolKey internal key;
    PoolId internal id;
    uint32 public immutable delayBlocks;
    uint32 public immutable ttlBlocks;
    uint128 public immutable bond;
    address public immutable beneficiary;

    enum Status {
        Outstanding,
        Revealed,
        Forfeited
    }

    struct Order {
        bytes32 commitment;
        address owner;
        uint256 madeAt;
        bool zeroForOne;
        int256 amount;
        bytes32 salt;
        Status status;
    }

    Order[] internal orders;
    /// @dev A revealed or swept hash can be committed again; a replay only counts while no fresh commitment backs it.
    mapping(bytes32 => bool) internal live;
    address[] internal traders;

    uint256 public ghostDeposited;
    uint256 public ghostRefunded;
    uint256 public ghostForfeited;
    uint256 public ghostDistributed;
    uint256 public outstandingBonds;
    uint256 public reveals;
    uint256 public sweeps;

    /// @dev Each flag records a swap or sweep that the hook accepted although its rules say it must refuse it.
    bool public ghostRevealedOutsideWindow;
    bool public ghostReplayAccepted;
    bool public ghostUncommittedAccepted;
    bool public ghostLiveBondSwept;
    bool public ghostRefundWrong;
    bool public ghostCallerPaid;

    constructor(CommitRevealDarkHook _hook, PoolSwapTest _router, PoolKey memory _key) {
        hook = _hook;
        router = _router;
        key = _key;
        id = _key.toId();
        (delayBlocks, ttlBlocks, bond, beneficiary) = _hook.configOf(id);
        MockERC20(Currency.unwrap(_key.currency0)).approve(address(router), type(uint256).max);
        MockERC20(Currency.unwrap(_key.currency1)).approve(address(router), type(uint256).max);
        for (uint256 i = 0; i < 4; i++) {
            traders.push(address(uint160(0x7EADE5 + i)));
        }
    }

    function orderCount() external view returns (uint256) {
        return orders.length;
    }

    function _limit(bool zeroForOne) internal pure returns (uint160) {
        return zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1;
    }

    function _swap(bool zeroForOne, int256 amount, bytes32 salt) internal returns (bool ok) {
        uint256 need = uint256(amount < 0 ? -amount : amount) * 2;
        MockERC20(Currency.unwrap(key.currency0)).mint(address(this), need);
        MockERC20(Currency.unwrap(key.currency1)).mint(address(this), need);
        try router.swap(
            key,
            SwapParams({zeroForOne: zeroForOne, amountSpecified: amount, sqrtPriceLimitX96: _limit(zeroForOne)}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            abi.encode(salt)
        ) {
            ok = true;
        } catch {
            ok = false;
        }
    }

    function commit(uint256 who, bool zeroForOne, uint256 size, bytes32 salt) external {
        address owner = traders[who % traders.length];
        int256 amount = -int256(bound(size, 1e12, 1e16));
        bytes32 c = hook.commitmentHash(id, zeroForOne, amount, _limit(zeroForOne), salt);
        (address existing,,) = hook.commitmentOf(c);
        if (existing != address(0)) return;
        vm.deal(owner, owner.balance + bond);
        vm.prank(owner);
        hook.commit{value: bond}(key, c);
        orders.push(Order(c, owner, block.number, zeroForOne, amount, salt, Status.Outstanding));
        live[c] = true;
        ghostDeposited += bond;
        outstandingBonds += bond;
    }

    /// @dev Scans forward from a random order for an outstanding one; with `preferRipe` it skips orders outside their
    /// window so valid reveals keep happening, and without it the hook is also tried on orders too early or too late.
    function reveal(uint256 index, bool preferRipe) external {
        uint256 n = orders.length;
        for (uint256 k = 0; k < n; k++) {
            Order storage o = orders[(index % n + k) % n];
            if (o.status != Status.Outstanding) continue;
            uint256 age = block.number - o.madeAt;
            bool ripe = age >= delayBlocks && age <= ttlBlocks;
            if (preferRipe && !ripe) continue;
            uint256 ownerBefore = o.owner.balance;
            if (!_swap(o.zeroForOne, o.amount, o.salt)) return;
            if (!ripe) ghostRevealedOutsideWindow = true;
            if (o.owner.balance != ownerBefore + bond) ghostRefundWrong = true;
            o.status = Status.Revealed;
            live[o.commitment] = false;
            outstandingBonds -= bond;
            ghostRefunded += bond;
            reveals++;
            return;
        }
    }

    function replay(uint256 index) external {
        if (orders.length == 0) return;
        Order storage o = orders[index % orders.length];
        if (o.status == Status.Outstanding || live[o.commitment]) return;
        if (_swap(o.zeroForOne, o.amount, o.salt)) ghostReplayAccepted = true;
    }

    function swapUncommitted(bool zeroForOne, uint256 size, bytes32 salt) external {
        int256 amount = -int256(bound(size, 1e12, 1e16));
        bytes32 c = hook.commitmentHash(id, zeroForOne, amount, _limit(zeroForOne), salt);
        (address existing,,) = hook.commitmentOf(c);
        if (existing != address(0)) return;
        if (_swap(zeroForOne, amount, salt)) ghostUncommittedAccepted = true;
    }

    /// @dev Scans like `reveal`: with `preferExpired` it targets sweepable orders, without it live ones are tried too.
    function sweep(uint256 index, bool preferExpired) external {
        uint256 n = orders.length;
        for (uint256 k = 0; k < n; k++) {
            Order storage o = orders[(index % n + k) % n];
            if (o.status != Status.Outstanding) continue;
            bool expired = block.number > o.madeAt + ttlBlocks;
            if (preferExpired && !expired) continue;
            try hook.sweepExpired(key, o.commitment) {
                if (!expired) ghostLiveBondSwept = true;
                o.status = Status.Forfeited;
                live[o.commitment] = false;
                outstandingBonds -= bond;
                ghostForfeited += bond;
                sweeps++;
            } catch {}
            return;
        }
    }

    /// @dev Triggered by an arbitrary caller: whoever calls, the pot may only ever reach the configured beneficiary.
    function distribute(address caller) external {
        uint256 amount = hook.forfeited(id);
        if (amount == 0 || caller == address(hook)) return;
        uint256 callerBefore = caller.balance;
        vm.prank(caller);
        hook.distributeForfeited(key);
        if (caller != beneficiary && caller.balance != callerBefore) ghostCallerPaid = true;
        ghostDistributed += amount;
    }

    function advance(uint256 blocks) external {
        vm.roll(block.number + bound(blocks, 1, 8));
    }
}

/**
 * @title CommitRevealDarkInvariantTest
 * @notice Stateful fuzzing of the hook's two promises, across random interleavings of every public action:
 *
 *  Order flow: no swap executes without a commitment, a commitment executes at most once, and only inside its
 *  [madeAt + delay, madeAt + ttl] window; no live commitment can be swept.
 *
 *  Bond accounting: the hook's ETH balance is exactly the outstanding bonds plus the forfeited pot, every bond ever
 *  posted is either still held, refunded to its owner in full, or forfeited, and the forfeited pot matches the ledger.
 *  Forfeited bonds reach only the pool's configured beneficiary, whoever triggers the payout.
 */
contract CommitRevealDarkInvariantTest is ForgeTest {
    CommitRevealDarkHook internal hook;
    PoolKey internal poolKey;
    PoolId internal poolId;
    CommitRevealDarkHandler internal handler;

    uint160 internal constant FLAGS = uint160(Hooks.AFTER_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG);
    address internal constant BENEFICIARY = address(0x51AC);

    function setUp() public {
        setUpForge();
        vm.roll(1000);
        hook = CommitRevealDarkHook(
            deployHookTo("src/hooks/CommitRevealDarkHook.sol:CommitRevealDarkHook", FLAGS, abi.encode(address(manager)))
        );
        poolKey = PoolKey(currency0, currency1, 3000, 60, IHooks(address(hook)));
        poolId = poolKey.toId();
        hook.configure(poolKey, CommitRevealDarkHook.Config({delayBlocks: 2, ttlBlocks: 20, bond: 0.01 ether, beneficiary: BENEFICIARY}));
        manager.initialize(poolKey, SQRT_PRICE_1_1);
        modifyLiquidityRouter.modifyLiquidity(
            poolKey, ModifyLiquidityParams(-12000, 12000, 1e21, bytes32(0)), ZERO_BYTES
        );

        handler = new CommitRevealDarkHandler(hook, swapRouter, poolKey);
        targetContract(address(handler));
    }

    function invariant_ethBalanceIsOutstandingBondsPlusForfeited() public view {
        assertEq(address(hook).balance, handler.outstandingBonds() + hook.forfeited(poolId), "bond ledger mismatch");
    }

    function invariant_everyBondIsHeldRefundedOrForfeited() public view {
        assertEq(
            handler.ghostDeposited(),
            handler.outstandingBonds() + handler.ghostRefunded() + handler.ghostForfeited(),
            "a bond went missing"
        );
        assertEq(hook.forfeited(poolId), handler.ghostForfeited() - handler.ghostDistributed(), "forfeited pot");
    }

    /// @dev Distribution is permissionless, so whoever triggers it must never be paid: only the configured beneficiary.
    function invariant_forfeitedBondsOnlyReachTheBeneficiary() public view {
        assertEq(BENEFICIARY.balance, handler.ghostDistributed(), "the beneficiary did not receive every distribution");
        assertFalse(handler.ghostCallerPaid(), "a caller was paid by distributeForfeited");
    }

    function invariant_noSwapWithoutAValidCommitment() public view {
        assertFalse(handler.ghostUncommittedAccepted(), "an uncommitted swap executed");
        assertFalse(handler.ghostReplayAccepted(), "a commitment executed twice");
        assertFalse(handler.ghostRevealedOutsideWindow(), "a commitment executed outside its window");
    }

    function invariant_bondsAreRefundedInFullAndOnlySweptWhenExpired() public view {
        assertFalse(handler.ghostRefundWrong(), "a reveal did not refund exactly the bond");
        assertFalse(handler.ghostLiveBondSwept(), "a live bond was swept");
    }

    /// @dev Guards against a vacuous pass: every run must have committed and revealed for the ledger to mean anything.
    function afterInvariant() public view {
        assertGt(handler.orderCount(), 0, "no commitment was made in this run");
        assertGt(handler.reveals(), 0, "no commitment was revealed in this run");
    }
}
