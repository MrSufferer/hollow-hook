// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// Uniswap Imports
import {BaseHook} from "v4-periphery/src/utils/BaseHook.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {SwapParams, ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {BeforeSwapDelta, BeforeSwapDeltaLibrary} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";

// FHE Imports
import {FHE, euint128} from "@fhenixprotocol/cofhe-contracts/FHE.sol";

/// @title PrivateLiquidityTracker
/// @notice Tracks cumulative liquidity changes using FHE
contract PrivateLiquidityTracker is BaseHook {
    using PoolIdLibrary for PoolKey;
    using FHE for uint256;

    mapping(PoolId => euint128) public token0Accumulator;
    mapping(PoolId => euint128) public token1Accumulator;
    mapping(PoolId => address) public poolOwner;

    struct DecryptionRequest {
        euint128 token0Handle;
        euint128 token1Handle;
        bool requested;
    }

    mapping(PoolId => DecryptionRequest) public decryptionRequests;

    event LiquidityTracked(PoolId indexed poolId, bool isAddition);
    event DecryptionRequested(PoolId indexed poolId, address indexed owner);

    constructor(IPoolManager _poolManager) BaseHook(_poolManager) {}

    function getHookPermissions()
        public
        pure
        override
        returns (Hooks.Permissions memory)
    {
        return Hooks.Permissions({
            beforeInitialize: false,
            afterInitialize: true,
            beforeAddLiquidity: true,
            afterAddLiquidity: false,
            beforeRemoveLiquidity: true,
            afterRemoveLiquidity: false,
            beforeSwap: false,
            afterSwap: false,
            beforeDonate: false,
            afterDonate: false,
            beforeSwapReturnDelta: false,
            afterSwapReturnDelta: false,
            afterAddLiquidityReturnDelta: false,
            afterRemoveLiquidityReturnDelta: false
        });
    }

    function _afterInitialize(
        address,
        PoolKey calldata key,
        uint160,
        int24,
        bytes calldata
    ) internal returns (bytes4) {
        PoolId poolId = key.toId();
        poolOwner[poolId] = tx.origin;

        euint128 zero = FHE.asEuint128(0);
        token0Accumulator[poolId] = zero;
        token1Accumulator[poolId] = zero;
        FHE.allowThis(zero);

        return BaseHook.afterInitialize.selector;
    }

    function _beforeAddLiquidity(
        address,
        PoolKey calldata key,
        ModifyLiquidityParams calldata params,
        bytes calldata
    ) internal override returns (bytes4) {
        PoolId poolId = key.toId();

        int256 liquidityDelta = params.liquidityDelta;

        if (liquidityDelta > 0) {
            euint128 encAmount = FHE.asEuint128(uint128(uint256(liquidityDelta)));
            euint128 currentAcc = token0Accumulator[poolId];
            euint128 newAcc = currentAcc.add(encAmount);
            token0Accumulator[poolId] = newAcc;
            FHE.allowThis(newAcc);

            emit LiquidityTracked(poolId, true);
        }

        return BaseHook.beforeAddLiquidity.selector;
    }

    function _beforeRemoveLiquidity(
        address,
        PoolKey calldata key,
        ModifyLiquidityParams calldata params,
        bytes calldata
    ) internal override returns (bytes4) {
        PoolId poolId = key.toId();

        int256 liquidityDelta = params.liquidityDelta;

        if (liquidityDelta < 0) {
            uint128 absAmount = uint128(uint256(-liquidityDelta));
            euint128 encAmount = FHE.asEuint128(absAmount);
            euint128 currentAcc = token0Accumulator[poolId];
            euint128 newAcc = currentAcc.sub(encAmount);
            token0Accumulator[poolId] = newAcc;
            FHE.allowThis(newAcc);

            emit LiquidityTracked(poolId, false);
        }

        return BaseHook.beforeRemoveLiquidity.selector;
    }

    function requestDecryption(PoolKey calldata key) external {
        PoolId poolId = key.toId();
        require(msg.sender == poolOwner[poolId], "Only owner can decrypt");
        require(!decryptionRequests[poolId].requested, "Decryption already requested");

        euint128 acc0 = token0Accumulator[poolId];
        euint128 acc1 = token1Accumulator[poolId];

        FHE.decrypt(acc0);
        FHE.decrypt(acc1);

        decryptionRequests[poolId] = DecryptionRequest({
            token0Handle: acc0,
            token1Handle: acc1,
            requested: true
        });

        emit DecryptionRequested(poolId, msg.sender);
    }

    function getDecryptedMetrics(PoolKey calldata key)
        external
        view
        returns (uint128 token0Total, uint128 token1Total)
    {
        PoolId poolId = key.toId();
        DecryptionRequest memory request = decryptionRequests[poolId];
        require(request.requested, "No decryption requested");

        (uint128 value0, bool ready0) = FHE.getDecryptResultSafe(request.token0Handle);
        (uint128 value1, bool ready1) = FHE.getDecryptResultSafe(request.token1Handle);

        require(ready0 && ready1, "Decryption not ready yet");
        return (value0, value1);
    }

    function isDecryptionReady(PoolKey calldata key)
        external
        view
        returns (bool requested, bool ready)
    {
        PoolId poolId = key.toId();
        DecryptionRequest memory request = decryptionRequests[poolId];

        if (!request.requested) {
            return (false, false);
        }

        (, bool ready0) = FHE.getDecryptResultSafe(request.token0Handle);
        (, bool ready1) = FHE.getDecryptResultSafe(request.token1Handle);

        return (true, ready0 && ready1);
    }

    function resetTracking(PoolKey calldata key) external {
        PoolId poolId = key.toId();
        require(msg.sender == poolOwner[poolId], "Only owner can reset");

        euint128 zero = FHE.asEuint128(0);
        token0Accumulator[poolId] = zero;
        token1Accumulator[poolId] = zero;
        FHE.allowThis(zero);

        delete decryptionRequests[poolId];
    }
}
