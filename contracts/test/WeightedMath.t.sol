// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {UD60x18, ud} from "@prb/math/UD60x18.sol";

import {WeightedMath} from "src/libraries/WeightedMath.sol";

/// @dev External wrappers, so a reverting quote can be caught and skipped.
contract WeightedMathHarness {
    function amountOut(uint256 reserveIn, uint256 reserveOut, UD60x18 wIn, UD60x18 wOut, uint256 input)
        external
        pure
        returns (uint256)
    {
        return WeightedMath.amountOut(reserveIn, reserveOut, wIn, wOut, input);
    }

    function amountIn(uint256 reserveIn, uint256 reserveOut, UD60x18 wIn, UD60x18 wOut, uint256 output)
        external
        pure
        returns (uint256)
    {
        return WeightedMath.amountIn(reserveIn, reserveOut, wIn, wOut, output);
    }
}

contract WeightedMathTest is Test {
    WeightedMathHarness internal math;

    function setUp() public {
        math = new WeightedMathHarness();
    }

    /// @dev The pool state and trade the stateful suite found: a lopsided pool, a dust-sized sell bought straight back.
    function test_aDustRoundTripInALopsidedPoolDoesNotPayTheTrader() public view {
        UD60x18 w0 = ud(0.7179e18);
        UD60x18 w1 = ud(1e18).sub(w0);
        uint256 r0 = 11_857_374_570_626_443_807_115;
        uint256 r1 = 59_175_064_829_041_501_170;
        uint256 size = 1_000_002;

        uint256 out = math.amountOut(r0, r1, w0, w1, size);
        uint256 cost = math.amountIn(r1 - out, r0 + size, w1, w0, size);
        assertGe(cost, out, "buying the same currency0 back cost less than selling it paid");
    }

    /// @dev With no fee at all, selling any amount and buying exactly that amount back never leaves the trader ahead.
    /// Each leg must round against the trader, including the error in the fixed-point power.
    function testFuzz_aRoundTripNeverPaysTheTrader(uint256 rIn, uint256 rOut, uint256 weightInBps, uint256 size)
        public
        view
    {
        rIn = bound(rIn, 1e6, 1e27);
        rOut = bound(rOut, 1e6, 1e27);
        weightInBps = bound(weightInBps, 1_000, 9_000);
        size = bound(size, 1, rIn);
        UD60x18 wIn = ud(weightInBps * 1e14);
        UD60x18 wOut = ud(1e18).sub(wIn);

        uint256 out;
        try math.amountOut(rIn, rOut, wIn, wOut, size) returns (uint256 o) {
            out = o;
        } catch {
            return;
        }
        if (out == 0 || out >= rOut) return;
        try math.amountIn(rOut - out, rIn + size, wOut, wIn, size) returns (uint256 cost) {
            assertGe(cost, out, "a round trip paid the trader");
        } catch {}
    }
}
