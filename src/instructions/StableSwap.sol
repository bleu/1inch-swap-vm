// SPDX-License-Identifier: LicenseRef-Degensoft-SwapVM-1.1
pragma solidity 0.8.30;

/// @custom:license-url https://github.com/1inch/swap-vm/blob/main/LICENSES/SwapVM-1.1.txt
/// @custom:copyright © 2025 Degensoft Ltd

import {
    IERC20Metadata
} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {Calldata} from "../libs/Calldata.sol";
import {SwapQuery, SwapRegisters} from "../libs/VM.sol";
import {StableMath} from "../libs/math/StableMath.sol";

library StableSwapArgsBuilder {
    using Calldata for bytes;

    error StableSwapMissingAmplificationParameter();

    function build(
        address target,
        uint256 amplificationParameter
    ) internal pure returns (bytes memory) {
        return abi.encodePacked(target, amplificationParameter);
    }

    function parseAmplificationParameter(
        bytes calldata args
    ) internal pure returns (uint256 amplificationParameter) {
        amplificationParameter = uint256(
            bytes32(
                args.slice(
                    0,
                    32,
                    StableSwapMissingAmplificationParameter.selector
                )
            )
        );
    }
}

/**
 * @title StableSwap
 * @notice Implements Curve's StableSwap formula for swaps between two tokens
 * @dev Uses the StableMath library which implements the Curve stable swap algorithm.
 * The amplification parameter controls how similar to a constant sum (A -> infinity)
 * or constant product (A -> 0) the curve behaves.
 *
 * This contract is meant to be used as an Extruction target.
 */
contract StableSwap {
    error StableSwapRecomputeDetected();
    error StableSwapRequiresBothBalancesNonZero(
        uint256 balanceIn,
        uint256 balanceOut
    );

    uint256 private constant _SCALING_FACTOR_DECIMALS = 18;

    /**
     * @notice Scales an amount from token decimals to 18 decimals
     * @param amount The amount in token's native decimals
     * @param tokenDecimals The token's decimals
     * @return The amount scaled to 18 decimals
     */
    function _scaleUp(
        uint256 amount,
        uint8 tokenDecimals
    ) private pure returns (uint256) {
        if (tokenDecimals == _SCALING_FACTOR_DECIMALS) {
            return amount;
        } else if (tokenDecimals < _SCALING_FACTOR_DECIMALS) {
            return amount * (10 ** (_SCALING_FACTOR_DECIMALS - tokenDecimals));
        } else {
            return amount / (10 ** (tokenDecimals - _SCALING_FACTOR_DECIMALS));
        }
    }

    /**
     * @notice Scales an amount from 18 decimals back to token decimals
     * @param amount The amount in 18 decimals
     * @param tokenDecimals The token's decimals
     * @return The amount in token's native decimals
     */
    function _scaleDown(
        uint256 amount,
        uint8 tokenDecimals
    ) private pure returns (uint256) {
        if (tokenDecimals == _SCALING_FACTOR_DECIMALS) {
            return amount;
        } else if (tokenDecimals < _SCALING_FACTOR_DECIMALS) {
            return amount / (10 ** (_SCALING_FACTOR_DECIMALS - tokenDecimals));
        } else {
            return amount * (10 ** (tokenDecimals - _SCALING_FACTOR_DECIMALS));
        }
    }

    /**
     * @notice Executes a stable swap using the Curve formula
     * @dev All amounts are scaled to 18 decimals for computation, then scaled back
     * @param nextPC The next program counter value
     * @param query The swap query information
     * @param swap The current swap state
     * @param args Encoded amplification parameter (uint256, 32 bytes)
     * @return updatedNextPC The next program counter (unchanged)
     * @return choppedLength Amount of taker data consumed (0)
     * @return updatedSwap The updated swap state with computed amounts
     */
    function extruction(
        bool /* isStaticContext */,
        uint256 nextPC,
        SwapQuery calldata query,
        SwapRegisters calldata swap,
        bytes calldata args,
        bytes calldata /* takerData */
    )
        external
        view
        returns (
            uint256 updatedNextPC,
            uint256 choppedLength,
            SwapRegisters memory updatedSwap
        )
    {
        require(
            swap.balanceIn > 0 && swap.balanceOut > 0,
            StableSwapRequiresBothBalancesNonZero(
                swap.balanceIn,
                swap.balanceOut
            )
        );

        // Parse amplification parameter from args
        uint256 amplificationParameter = StableSwapArgsBuilder
            .parseAmplificationParameter(args);

        // Get token decimals
        uint8 decimalsIn = IERC20Metadata(query.tokenIn).decimals();
        uint8 decimalsOut = IERC20Metadata(query.tokenOut).decimals();

        // Scale balances to 18 decimals for StableMath
        uint256 balanceInScaled18 = _scaleUp(swap.balanceIn, decimalsIn);
        uint256 balanceOutScaled18 = _scaleUp(swap.balanceOut, decimalsOut);

        // Compute invariant with scaled balances
        uint256 invariant = StableMath.computeInvariant(
            amplificationParameter,
            balanceInScaled18,
            balanceOutScaled18
        );

        // Copy swap state
        updatedSwap = swap;

        if (query.isExactIn) {
            require(swap.amountOut == 0, StableSwapRecomputeDetected());

            // Scale input amount to 18 decimals
            uint256 amountInScaled18 = _scaleUp(swap.amountIn, decimalsIn);

            // Compute amountOut given exact amountIn (in 18 decimals)
            uint256 amountOutScaled18 = StableMath.computeOutGivenExactIn(
                amplificationParameter,
                balanceInScaled18,
                balanceOutScaled18,
                amountInScaled18,
                invariant
            );

            // Scale result back to token's native decimals
            updatedSwap.amountOut = _scaleDown(amountOutScaled18, decimalsOut);
        } else {
            require(swap.amountIn == 0, StableSwapRecomputeDetected());

            // Scale output amount to 18 decimals
            uint256 amountOutScaled18 = _scaleUp(swap.amountOut, decimalsOut);

            // Compute amountIn given exact amountOut (in 18 decimals)
            uint256 amountInScaled18 = StableMath.computeInGivenExactOut(
                amplificationParameter,
                balanceInScaled18,
                balanceOutScaled18,
                amountOutScaled18,
                invariant
            );

            // Scale result back to token's native decimals
            updatedSwap.amountIn = _scaleDown(amountInScaled18, decimalsIn);
        }

        updatedNextPC = nextPC;
        choppedLength = 0; // We don't consume any taker data
    }
}
