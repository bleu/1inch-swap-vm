// SPDX-License-Identifier: GPL-3.0-or-later

pragma solidity ^0.8.24;

import {FixedPoint} from "./FixedPoint.sol";

/**
 * @notice Stable Pool math library for two-token pools based on Curve's `StableSwap`.
 * @dev See https://docs.curve.fi/references/whitepapers/stableswap/
 *
 * This is a simplified version optimized for exactly two tokens.
 * For security reasons, to help ensure that for all possible "round trip" paths the caller always receives the same
 * or fewer tokens than supplied, we have used precise math (i.e., '*', '/' vs. FixedPoint) whenever possible, and
 * chosen the rounding direction to favor the protocol elsewhere.
 *
 * `computeInvariant` does not use the rounding direction from `IBasePool`, effectively always rounding down to match
 * the Curve implementation.
 */
library StableMath {
    using FixedPoint for uint256;

    // Some variables have non mixed case names (e.g. P_D) that relate to the mathematical derivations.
    // solhint-disable private-vars-leading-underscore, var-name-mixedcase

    /// @notice The iterations to calculate the invariant didn't converge.
    error StableInvariantDidNotConverge();

    /// @notice The iterations to calculate the balance didn't converge.
    error StableComputeBalanceDidNotConverge();

    uint256 internal constant MIN_AMP = 1;
    uint256 internal constant MAX_AMP = 50000;
    uint256 internal constant AMP_PRECISION = 1e3;

    // Hardcoded for two tokens
    uint256 private constant _NUM_TOKENS = 2;

    /**
     * @notice Computes the invariant for a two-token pool.
     * @dev It uses the Newton-Raphson approximation. The amplification parameter is given by: A n^(n-1).
     * There is no closed-form solution, so the calculation is iterative and may revert.
     * Optimized for exactly two tokens (n=2).
     *
     * @param amplificationParameter The current amplification parameter
     * @param balanceIn The balance of the input token
     * @param balanceOut The balance of the output token
     * @return invariant The calculated invariant of the pool
     */
    function computeInvariant(
        uint256 amplificationParameter,
        uint256 balanceIn,
        uint256 balanceOut
    ) internal pure returns (uint256) {
        /**********************************************************************************************
        // invariant for n=2                                                                         //
        // D = invariant                                                  D^3                        //
        // A = amplification coefficient      A * 4 * S + D = A * D * 4 + -------                    //
        // S = sum of balances (balanceIn + balanceOut)                    4 * P                     //
        // P = product of balances (balanceIn * balanceOut)                                          //
        // n = 2 (number of tokens, hardcoded)                                                       //
        **********************************************************************************************/

        uint256 sum = balanceIn + balanceOut; // S
        if (sum == 0) {
            return 0;
        }

        uint256 prevInvariant; // Dprev in the Curve version
        uint256 invariant = sum; // D in the Curve version
        uint256 ampTimesTotal = amplificationParameter * _NUM_TOKENS; // Ann = A * 2

        for (uint256 i = 0; i < 255; ++i) {
            // For n=2: D_P = D * D / (balance0 * 2) * D / (balance1 * 2) = D^3 / (4 * balance0 * balance1)
            uint256 D_P = invariant;
            D_P = (D_P * invariant) / (balanceIn * _NUM_TOKENS);
            D_P = (D_P * invariant) / (balanceOut * _NUM_TOKENS);

            prevInvariant = invariant;

            invariant =
                ((((ampTimesTotal * sum) / AMP_PRECISION) + (D_P * _NUM_TOKENS)) *
                    invariant) /
                ((((ampTimesTotal - AMP_PRECISION) * invariant) /
                    AMP_PRECISION) + ((_NUM_TOKENS + 1) * D_P));

            unchecked {
                // We are explicitly checking the magnitudes here, so can use unchecked math.
                if (invariant > prevInvariant) {
                    if (invariant - prevInvariant <= 1) {
                        return invariant;
                    }
                } else if (prevInvariant - invariant <= 1) {
                    return invariant;
                }
            }
        }

        revert StableInvariantDidNotConverge();
    }

    /**
     * @notice Computes the required `amountOut` of tokenOut, for `amountIn` of tokenIn.
     * @dev The calculation uses the Newton-Raphson approximation.
     * Optimized for exactly two tokens (n=2).
     * @param amplificationParameter The current amplification factor
     * @param balanceIn The current balance of tokenIn
     * @param balanceOut The current balance of tokenOut
     * @param amountIn The exact amount of tokenIn being swapped
     * @param invariant The current invariant
     * @return amountOut The calculated amount of tokenOut to receive
     */
    function computeOutGivenExactIn(
        uint256 amplificationParameter,
        uint256 balanceIn,
        uint256 balanceOut,
        uint256 amountIn,
        uint256 invariant
    ) internal pure returns (uint256) {
        /**************************************************************************************************************
        // outGivenExactIn for n=2                                                                                   //
        // ay = amount out to calculate                                                                              //
        // by = balance token out                                                                                    //
        // y = by - ay (finalBalanceOut)                                                                             //
        // bx = balance token in                                                                                     //
        // x = bx + ax (balanceIn + amountIn)                                                                        //
        // D = invariant                                               D                     D^3                      //
        // A = amplification coefficient               y^2 + ( S + ----------  - D) * y -  ------------- = 0         //
        // n = 2                                                      (A * 4)               A * 16 * P                //
        // S = sum of final balances but y = (bx + ax) = balanceIn + amountIn                                        //
        // P = product of final balances but y = (bx + ax) = balanceIn + amountIn                                    //
        **************************************************************************************************************/

        // New balance after adding amountIn
        uint256 newBalanceIn = balanceIn + amountIn;

        // `computeBalance` rounds up, computing the new balanceOut after the swap
        uint256 finalBalanceOut = computeBalance(
            amplificationParameter,
            newBalanceIn,
            invariant
        );

        // Amount out, so we round down overall.
        // Note: We don't subtract an additional 1 here because computeBalance already rounds up,
        // which provides sufficient protection. Subtracting 1 would cause the invariant to decrease
        // too much when recomputed, leading to incorrect pricing on subsequent swaps.
        return balanceOut - finalBalanceOut;
    }

    /**
     * @notice Computes the required `amountIn` of tokenIn, for `amountOut` of tokenOut.
     * @dev The calculation uses the Newton-Raphson approximation.
     * Optimized for exactly two tokens (n=2).
     * @param amplificationParameter The current amplification factor
     * @param balanceIn The current balance of tokenIn
     * @param balanceOut The current balance of tokenOut
     * @param amountOut The exact amount of tokenOut desired
     * @param invariant The current invariant
     * @return amountIn The calculated amount of tokenIn required
     */
    function computeInGivenExactOut(
        uint256 amplificationParameter,
        uint256 balanceIn,
        uint256 balanceOut,
        uint256 amountOut,
        uint256 invariant
    ) internal pure returns (uint256) {
        /**************************************************************************************************************
        // inGivenExactOut for n=2                                                                                   //
        // ax = amount in to calculate                                                                               //
        // bx = balance token in                                                                                     //
        // x = bx + ax (finalBalanceIn)                                                                              //
        // by = balance token out                                                                                    //
        // y = by - ay (balanceOut - amountOut)                                                                      //
        // D = invariant                                                D                     D^3                     //
        // A = amplification coefficient               x^2 + ( S + ----------  - D) * x -  ------------- = 0         //
        // n = 2                                                      (A * 4)               A * 16 * P                //
        // S = sum of final balances but x = (by - ay) = balanceOut - amountOut                                      //
        // P = product of final balances but x = (by - ay) = balanceOut - amountOut                                  //
        **************************************************************************************************************/

        // New balance after removing amountOut
        uint256 newBalanceOut = balanceOut - amountOut;

        // `computeBalance` rounds up, computing the new balanceIn after the swap
        uint256 finalBalanceIn = computeBalance(
            amplificationParameter,
            newBalanceOut,
            invariant
        );

        // Amount in, so we round up overall.
        // Note: We don't add an additional 1 here because computeBalance already rounds up,
        // which provides sufficient protection. Adding 1 would cause the invariant to change
        // too much when recomputed, leading to incorrect pricing on subsequent swaps.
        return finalBalanceIn - balanceIn;
    }

    /**
     * @notice Calculate one token balance given the other token balance and the invariant.
     * @dev Rounds result up overall. There is no closed-form solution, so the calculation is iterative and may revert.
     * Optimized for exactly two tokens (n=2).
     * @param amplificationParameter The current amplification factor
     * @param otherBalance The balance of the other token (the known balance)
     * @param invariant The current invariant
     * @return tokenBalance The calculated balance that matches the given invariant
     */
    function computeBalance(
        uint256 amplificationParameter,
        uint256 otherBalance,
        uint256 invariant
    ) internal pure returns (uint256) {
        /**************************************************************************************************************
        // For n=2, we're solving for one balance given the other                                                    //
        // y^2 + (S + D/(A*4) - D) * y - D^3/(A*16*P) = 0                                                            //
        // where S = otherBalance (sum of all balances except the one we're solving for)                             //
        // P is computed iteratively using both balances (Newton-Raphson)                                            //
        **************************************************************************************************************/

        uint256 ampTimesTotal = amplificationParameter * _NUM_TOKENS; // A * 2
        uint256 sum = otherBalance; // S = otherBalance (for n=2)

        // Use divUpRaw with inv2, as it is a "raw" 36 decimal value.
        uint256 inv2 = invariant * invariant;

        uint256 b = sum + ((invariant * AMP_PRECISION) / ampTimesTotal);

        // We iterate to find the balance.
        uint256 prevTokenBalance = 0;
        // We multiply the first iteration outside the loop with the invariant to set the value of the
        // initial approximation.
        uint256 tokenBalance = invariant;

        for (uint256 i = 0; i < 255; ++i) {
            prevTokenBalance = tokenBalance;

            // For n=2: P_D = D * D / (otherBalance * 2) / (tokenBalance * 2)
            //             = D^2 / (4 * otherBalance * tokenBalance)
            uint256 P_D = invariant;
            P_D = (P_D * invariant) / (otherBalance * _NUM_TOKENS);
            P_D = (P_D * invariant) / (tokenBalance * _NUM_TOKENS);

            // c = D^3 / (A * 4 * P_D) = D^3 * tokenBalance * otherBalance * 4 / (D^2 * A * 4)
            //   = D * tokenBalance * otherBalance / A
            // But we need to multiply by tokenBalance at the end for the formula
            uint256 c = (inv2 * AMP_PRECISION).divUpRaw(ampTimesTotal * P_D) * tokenBalance;

            // Use divUpRaw with tokenBalance, as it is a "raw" 36 decimal value.
            tokenBalance = ((tokenBalance * tokenBalance) + c).divUpRaw(
                (tokenBalance * 2) + b - invariant
            );

            // We are explicitly checking the magnitudes here, so can use unchecked math.
            unchecked {
                if (tokenBalance > prevTokenBalance) {
                    if (tokenBalance - prevTokenBalance <= 1) {
                        return tokenBalance;
                    }
                } else if (prevTokenBalance - tokenBalance <= 1) {
                    return tokenBalance;
                }
            }
        }

        revert StableComputeBalanceDidNotConverge();
    }
}
