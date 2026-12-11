// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.26;

import {UD60x18, ud} from "@prb/math/UD60x18.sol";

/**
 * @title WeightedMath
 * @notice The weighted geometric-mean invariant, `x^w * y^(1-w) = k`, and the swap maths that follows from it.
 *
 * @dev Shared by every curve in this catalogue whose pricing is a weighted product. A pool with a fixed weight uses
 * it directly; a pool whose weight moves on a schedule passes a different weight each time it is called, and nothing
 * else has to change, because the invariant is evaluated fresh on every quote rather than stored.
 *
 * All exponents are real numbers, so this needs a genuine `pow` rather than repeated squaring. Rounding is stated at
 * each function: an exact-input quote rounds the output down and an exact-output quote rounds the input up, both
 * against the trader, because a curve that rounds the other way is a curve that pays somebody to round-trip it.
 */
library WeightedMath {
    /// @dev The pool cannot fill the swap without emptying the side being bought.
    error InsufficientReserves();

    /// @notice The invariant `x^w0 * y^w1`, where the weights are in 18 decimals and sum to one.
    function invariant(uint256 reserve0, uint256 reserve1, UD60x18 weight0) internal pure returns (uint256) {
        if (reserve0 == 0 || reserve1 == 0) return 0;
        UD60x18 weight1 = ud(1e18).sub(weight0);
        return ud(reserve0).pow(weight0).mul(ud(reserve1).pow(weight1)).unwrap();
    }

    /**
     * @notice The marginal price of currency0 in currency1, in 18 decimals.
     * @dev `(y / w1) / (x / w0)`. At equal weights and equal reserves this is one, as a constant-product pool is.
     */
    function spotPrice(uint256 reserve0, uint256 reserve1, UD60x18 weight0) internal pure returns (uint256) {
        if (reserve0 == 0 || reserve1 == 0) return 0;
        UD60x18 weight1 = ud(1e18).sub(weight0);
        return ud(reserve1).div(weight1).div(ud(reserve0).div(weight0)).unwrap();
    }

    /**
     * @dev Relative error allowed for in a fixed-point power, in 18 decimals (1e-14).
     *
     * `pow` is `exp2(log2(x) * y)`, and both halves are iterative approximations that are not exact in the last
     * digits. Rounding each operation in the right direction is not enough when the power itself can land a few units
     * either side of the true value: on a dust-sized trade in a lopsided pool that error is larger than the trade's
     * own rounding, and it pays the trader. Widening the power by this margin in the direction that favours the pool
     * covers it, at a cost of one part in 1e14 of a reserve on each quote. The figure is the one Balancer's weighted
     * maths uses for the same purpose.
     */
    uint256 internal constant MAX_POW_RELATIVE_ERROR = 1e4;

    uint256 private constant ONE = 1e18;

    /**
     * @notice Output for a given input, rounded down.
     * @dev `out = reserveOut * (1 - (reserveIn / (reserveIn + in))^(wIn / wOut))`. Every step rounds so the output
     * comes out smaller: the base and the power are rounded up (a larger power is a smaller output), the exponent
     * down (the base is below one, so a smaller exponent is a larger power), and the final product down.
     */
    function amountOut(uint256 reserveIn, uint256 reserveOut, UD60x18 weightIn, UD60x18 weightOut, uint256 input)
        internal
        pure
        returns (uint256)
    {
        if (reserveIn == 0 || reserveOut == 0) revert InsufficientReserves();
        uint256 base = _divUp(reserveIn, reserveIn + input);
        uint256 power = _powUp(base, weightIn.div(weightOut));
        if (power >= ONE) return 0;
        return ud(reserveOut).mul(ud(ONE - power)).unwrap();
    }

    /**
     * @notice Input required for a given output, rounded up.
     * @dev `in = reserveIn * ((reserveOut / (reserveOut - out))^(wOut / wIn) - 1)`. Every step rounds so the input
     * comes out larger: the base, the exponent (the base is above one, so a larger exponent is a larger power), the
     * power and the final product are all rounded up. An exact-output quote that rounds down is one the pool cannot
     * honour: it hands over the full output having been paid slightly less than the curve requires.
     */
    function amountIn(uint256 reserveIn, uint256 reserveOut, UD60x18 weightIn, UD60x18 weightOut, uint256 output)
        internal
        pure
        returns (uint256)
    {
        if (reserveIn == 0 || reserveOut == 0) revert InsufficientReserves();
        if (output >= reserveOut) revert InsufficientReserves();
        uint256 base = _divUp(reserveOut, reserveOut - output);
        uint256 power = _powUp(base, ud(_divUp(weightOut.unwrap(), weightIn.unwrap())));
        return _mulUp(reserveIn, power - ONE);
    }

    /// @dev `x^y` widened upwards by the power's worst-case error, so it is never below the true value.
    function _powUp(uint256 x, UD60x18 y) private pure returns (uint256) {
        uint256 raw = ud(x).pow(y).unwrap();
        return raw + _mulUp(raw, MAX_POW_RELATIVE_ERROR) + 1;
    }

    /// @dev `a / b` in 18 decimals, rounded up.
    function _divUp(uint256 a, uint256 b) private pure returns (uint256) {
        return (a * ONE + b - 1) / b;
    }

    /// @dev `a * b` in 18 decimals, rounded up.
    function _mulUp(uint256 a, uint256 b) private pure returns (uint256) {
        return (a * b + ONE - 1) / ONE;
    }
}
