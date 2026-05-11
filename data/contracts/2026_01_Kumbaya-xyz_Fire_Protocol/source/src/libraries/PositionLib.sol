// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { LiquidityAmounts } from "@uniswap/v4-periphery/src/libraries/LiquidityAmounts.sol";

/// @title PositionLib
/// @author Fire Protocol
/// @notice Library for V3 position calculations and tick alignment
/// @dev Handles overlapping bonding curve position math and tick spacing alignment
library PositionLib {
    /// @notice Align a tick to the nearest valid tick based on tick spacing
    /// @param tick The tick to align
    /// @param tickSpacing The tick spacing of the pool
    /// @param roundDown Whether to round down (true) or up (false)
    /// @return The aligned tick
    /// @dev For roundDown=true: rounds toward MIN_TICK
    ///      For roundDown=false: rounds toward MAX_TICK
    function alignTick(int24 tick, int24 tickSpacing, bool roundDown) internal pure returns (int24) {
        if (roundDown) {
            if (tick < 0) {
                // Negative ticks: round toward more negative
                return ((tick - tickSpacing + 1) / tickSpacing) * tickSpacing;
            } else {
                // Positive ticks: round toward zero
                return (tick / tickSpacing) * tickSpacing;
            }
        } else {
            if (tick < 0) {
                // Negative ticks: round toward zero
                return (tick / tickSpacing) * tickSpacing;
            } else {
                // Positive ticks: round toward more positive
                return ((tick + tickSpacing - 1) / tickSpacing) * tickSpacing;
            }
        }
    }

    /// @notice Calculate position tick boundaries for a bonding curve position
    /// @param index Position index (0-based)
    /// @param numPositions Total number of positions
    /// @param closeTick Starting tick (close to current price)
    /// @param farTick Far tick (graduation tick)
    /// @param tickSpacing Pool tick spacing
    /// @param isToken0 Whether the asset is token0
    /// @return tickLower Lower tick of the position
    /// @return tickUpper Upper tick of the position
    /// @dev Each position extends from its starting tick to the far tick.
    ///      This creates a wedge pattern where:
    ///      - Position 0 covers the full range [closeTick, farTick]
    ///      - Position 1 covers [closeTick + step, farTick]
    ///      - Position N-1 covers [closeTick + (N-1)*step, farTick]
    ///
    ///      As price moves toward farTick, it exits positions one by one,
    ///      reducing available liquidity (bonding curve effect).
    ///
    ///      Example with isToken0=true, 5 positions, closeTick=0, farTick=1000:
    ///      ```
    ///      Pos 0: [0,    1000]  ████████████████████
    ///      Pos 1: [200,  1000]      ████████████████
    ///      Pos 2: [400,  1000]          ████████████
    ///      Pos 3: [600,  1000]              ████████
    ///      Pos 4: [800,  1000]                  ████
    ///      ```
    function calculatePositionTicks(
        uint256 index,
        uint16 numPositions,
        int24 closeTick,
        int24 farTick,
        int24 tickSpacing,
        bool isToken0
    ) internal pure returns (int24 tickLower, int24 tickUpper) {
        // Calculate the spread (total tick range)
        int24 spread = farTick > closeTick ? farTick - closeTick : closeTick - farTick;

        // Calculate starting tick for this position
        // Each position starts at closeTick + (index * spread / numPositions)
        int24 startingTick;
        if (isToken0) {
            // Asset is token0: positions spread from closeTick toward farTick (higher tick)
            startingTick = closeTick + int24(int256((index * uint256(int256(spread))) / numPositions));
        } else {
            // Asset is token1: positions spread from closeTick toward farTick (lower tick)
            startingTick = closeTick - int24(int256((index * uint256(int256(spread))) / numPositions));
        }

        // Align starting tick to tick spacing
        startingTick = alignTick(startingTick, tickSpacing, isToken0);

        // Skip if starting tick equals far tick (no range)
        if (startingTick == farTick) {
            // Return invalid range that will be skipped
            tickLower = 0;
            tickUpper = 0;
            return (tickLower, tickUpper);
        }

        // Set tick boundaries: position extends from startingTick to farTick
        if (isToken0) {
            // For token0: lower tick is startingTick, upper tick is farTick
            tickLower = startingTick;
            tickUpper = farTick;
        } else {
            // For token1: lower tick is farTick, upper tick is startingTick
            tickLower = farTick;
            tickUpper = startingTick;
        }
    }

    /// @notice Calculate tail position ticks for post-graduation liquidity
    /// @param graduationTick The graduation tick
    /// @param tickSpacing Pool tick spacing
    /// @param isToken0 Whether the asset is token0
    /// @return tickLower Lower tick of the tail position
    /// @return tickUpper Upper tick of the tail position
    /// @dev Tail position extends from graduation tick to max/min tick
    function calculateTailTicks(
        int24 graduationTick,
        int24 tickSpacing,
        bool isToken0
    ) internal pure returns (int24 tickLower, int24 tickUpper) {
        if (isToken0) {
            // Tail extends from graduation to MAX_TICK
            tickLower = graduationTick;
            tickUpper = alignTick(TickMath.MAX_TICK, tickSpacing, true);
        } else {
            // Tail extends from MIN_TICK to graduation
            tickLower = alignTick(TickMath.MIN_TICK, tickSpacing, false);
            tickUpper = graduationTick;
        }
    }

    /// @notice Calculate tokens per position for even distribution
    /// @param totalTokens Total tokens to distribute
    /// @param numPositions Number of positions
    /// @return tokensPerPosition Tokens for each position
    /// @dev Integer division, remainder goes to last position
    function tokensPerPosition(
        uint256 totalTokens,
        uint16 numPositions
    ) internal pure returns (uint256) {
        return totalTokens / numPositions;
    }

    /// @notice Calculate liquidity for a position given token amount
    /// @param tickLower Lower tick of the position
    /// @param tickUpper Upper tick of the position
    /// @param isToken0 Whether the asset token is token0
    /// @param tokenAmount Amount of tokens to provide
    /// @return liquidity The liquidity amount for the position
    /// @dev Uses LiquidityAmounts library to compute liquidity from token amounts.
    ///      For bonding curve positions, we're providing only one token (the asset),
    ///      so we use getLiquidityForAmount0 or getLiquidityForAmount1 based on ordering.
    function calculateLiquidity(
        int24 tickLower,
        int24 tickUpper,
        bool isToken0,
        uint256 tokenAmount
    ) internal pure returns (uint128 liquidity) {
        uint160 sqrtRatioAX96 = TickMath.getSqrtPriceAtTick(tickLower);
        uint160 sqrtRatioBX96 = TickMath.getSqrtPriceAtTick(tickUpper);

        if (isToken0) {
            // Asset is token0, we're providing token0 only
            liquidity = LiquidityAmounts.getLiquidityForAmount0(sqrtRatioAX96, sqrtRatioBX96, tokenAmount);
        } else {
            // Asset is token1, we're providing token1 only
            liquidity = LiquidityAmounts.getLiquidityForAmount1(sqrtRatioAX96, sqrtRatioBX96, tokenAmount);
        }
    }

    /// @notice Calculate liquidity for a tail position (full-range after graduation)
    /// @param tickLower Lower tick of the position
    /// @param tickUpper Upper tick of the position
    /// @param sqrtPriceAtTail Current sqrt price at the tail tick (graduation tick)
    /// @param isToken0 Whether the asset token is token0
    /// @param assetAmount Amount of asset tokens
    /// @param reserveAmount Amount of reserve tokens (if any)
    /// @return liquidity The liquidity amount for the tail position
    /// @dev Tail positions may have both tokens if reserves exist
    function calculateTailLiquidity(
        int24 tickLower,
        int24 tickUpper,
        uint160 sqrtPriceAtTail,
        bool isToken0,
        uint256 assetAmount,
        uint256 reserveAmount
    ) internal pure returns (uint128 liquidity) {
        uint160 sqrtRatioAX96 = TickMath.getSqrtPriceAtTick(tickLower);
        uint160 sqrtRatioBX96 = TickMath.getSqrtPriceAtTick(tickUpper);

        if (isToken0) {
            // Asset is token0
            liquidity = LiquidityAmounts.getLiquidityForAmounts(
                sqrtPriceAtTail,
                sqrtRatioAX96,
                sqrtRatioBX96,
                assetAmount,
                reserveAmount
            );
        } else {
            // Asset is token1
            liquidity = LiquidityAmounts.getLiquidityForAmounts(
                sqrtPriceAtTail,
                sqrtRatioAX96,
                sqrtRatioBX96,
                reserveAmount,
                assetAmount
            );
        }
    }
}
