// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {BaseHook} from "./BaseHook.sol";
import {Hooks} from "../lib/v4-core/src/libraries/Hooks.sol";
import {IPoolManager} from "../lib/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "../lib/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "../lib/v4-core/src/types/PoolId.sol";
import {BalanceDelta} from "../lib/v4-core/src/types/BalanceDelta.sol";
import {BeforeSwapDelta, BeforeSwapDeltaLibrary, toBeforeSwapDelta} from "../lib/v4-core/src/types/BeforeSwapDelta.sol";
import {Currency, CurrencyLibrary} from "../lib/v4-core/src/types/Currency.sol";
import {IERC20} from "../lib/v4-core/lib/openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "../lib/v4-core/lib/openzeppelin-contracts/contracts/token/ERC20/utils/SafeERC20.sol";
import {FHE, euint128, ebool} from "@fhenixprotocol/cofhe-contracts/FHE.sol";

contract PrivatePerpsHook is BaseHook {
    using PoolIdLibrary for PoolKey;
    using CurrencyLibrary for Currency;
    using SafeERC20 for IERC20;
    using FHE for uint256;

    error MarketNotInitialized();
    error LiquidityForbidden();
    error InvalidOperation();
    error PositionExists();
    error PositionMissing();
    error InsufficientMargin();
    error InsufficientBalance();

    struct Market {
        uint256 virtualBase;
        uint256 virtualQuote;
        uint256 k;
        int256 globalFundingIndex;
        uint256 lastFundingTime;
        uint256 lastSnapshotTime;
        bool initialized;
    }
    
    struct EncryptedDeltas {
        euint128 baseDeltaIncrease;
        euint128 baseDeltaDecrease;
        euint128 quoteDeltaIncrease;
        euint128 quoteDeltaDecrease;
        bool initialized;
    }
    
    struct SnapshotDecryptionRequest {
        euint128 baseDeltaIncreaseHandle;
        euint128 baseDeltaDecreaseHandle;
        euint128 quoteDeltaIncreaseHandle;
        euint128 quoteDeltaDecreaseHandle;
        bool requested;
    }

    struct Trade {
        uint8 operation;
        uint256 size;
        uint256 margin;
        address trader;
    }

    struct PrivatePosition {
        euint128 size;
        euint128 margin;
        ebool isLong;
        uint256 sizePlaintext;
        bool isLongPlaintext;
        bool exists;
    }

    struct DecryptionRequest {
        euint128 sizeHandle;
        euint128 marginHandle;
        ebool isLongHandle;
        bool requested;
    }

    mapping(PoolId => Market) public markets;
    mapping(PoolId => mapping(address => PrivatePosition)) private positions;
    mapping(PoolId => mapping(address => DecryptionRequest)) private decryptionRequests;
    mapping(PoolId => EncryptedDeltas) private encryptedDeltas;
    mapping(PoolId => SnapshotDecryptionRequest) private snapshotRequests;
    mapping(address => uint256) private lockedMargin;

    IERC20 public immutable quoteToken;
    uint256 public constant INITIAL_PRICE = 2000e18;
    uint256 public constant MAX_LEVERAGE = 20e18;
    uint256 public constant MIN_MARGIN = 10e6;
    uint256 public constant FUNDING_INTERVAL = 1 hours;
    uint256 public constant SNAPSHOT_INTERVAL = 1 hours;
    address public owner;

    event PositionOpened(PoolId indexed poolId, address indexed trader);
    event PositionClosed(PoolId indexed poolId, address indexed trader);
    event DecryptionRequested(PoolId indexed poolId, address indexed trader);
    event VirtualReservesUpdated(PoolId indexed poolId, uint256 virtualBase, uint256 virtualQuote);
    event FundingIndexUpdated(PoolId indexed poolId, int256 fundingIndex);
    event SnapshotDecryptionRequested(PoolId indexed poolId);
    event SnapshotUpdated(PoolId indexed poolId, uint256 virtualBase, uint256 virtualQuote);

    modifier onlyOwner() {
        if (msg.sender != owner) revert InvalidOperation();
        _;
    }

    constructor(IPoolManager poolManager, IERC20 quote, address initialOwner) BaseHook(poolManager) {
        quoteToken = quote;
        owner = initialOwner == address(0) ? msg.sender : initialOwner;
    }

    function getHookPermissions() public pure override returns (Hooks.Permissions memory) {
        return Hooks.Permissions({
            beforeInitialize: false,
            afterInitialize: true,
            beforeAddLiquidity: true,
            afterAddLiquidity: false,
            beforeRemoveLiquidity: true,
            afterRemoveLiquidity: false,
            beforeSwap: true,
            afterSwap: true,
            beforeDonate: false,
            afterDonate: false,
            beforeSwapReturnDelta: true,
            afterSwapReturnDelta: false,
            afterAddLiquidityReturnDelta: false,
            afterRemoveLiquidityReturnDelta: false
        });
    }

    function _afterInitialize(address, PoolKey calldata key_, uint160, int24) internal override returns (bytes4) {
        PoolId poolId = key_.toId();
        Market storage m = markets[poolId];
        uint256 virtualQuote = 1_000_000e6;
        uint256 virtualBase = (virtualQuote * 1e12 * 1e18) / INITIAL_PRICE;
        uint256 k = virtualBase * virtualQuote;
        m.virtualBase = virtualBase;
        m.virtualQuote = virtualQuote;
        m.k = k;
        m.globalFundingIndex = 0;
        m.lastFundingTime = block.timestamp;
        m.lastSnapshotTime = block.timestamp;
        m.initialized = true;
        
        euint128 zero = FHE.asEuint128(0);
        encryptedDeltas[poolId] = EncryptedDeltas({
            baseDeltaIncrease: zero,
            baseDeltaDecrease: zero,
            quoteDeltaIncrease: zero,
            quoteDeltaDecrease: zero,
            initialized: true
        });
        FHE.allowThis(zero);
        
        return BaseHook.afterInitialize.selector;
    }

    function _beforeAddLiquidity(address, PoolKey calldata, IPoolManager.ModifyLiquidityParams calldata, bytes calldata) internal pure override returns (bytes4) {
        revert LiquidityForbidden();
    }

    function _beforeRemoveLiquidity(address, PoolKey calldata, IPoolManager.ModifyLiquidityParams calldata, bytes calldata) internal pure override returns (bytes4) {
        revert LiquidityForbidden();
    }

    function _beforeSwap(address, PoolKey calldata key, IPoolManager.SwapParams calldata params, bytes calldata hookData) internal override returns (bytes4, BeforeSwapDelta, uint24) {
        if (hookData.length == 0) {
            return (BaseHook.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, 0);
        }
        
        PoolId poolId = key.toId();
        Market storage m = markets[poolId];
        if (!m.initialized) revert MarketNotInitialized();
        
        Trade memory trade = abi.decode(hookData, (Trade));
        
        if (trade.operation == 0 || trade.operation == 1) {
            return _executeVAMMPricing(poolId, key, params, trade);
        } else if (trade.operation == 2) {
            return _executeVAMMPricingForClose(poolId, key, params, trade);
        }
        
        return (BaseHook.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, 0);
    }

    function _afterSwap(address, PoolKey calldata key_, IPoolManager.SwapParams calldata, BalanceDelta, bytes calldata hookData)
        internal
        override
        returns (bytes4, int128)
    {
        if (hookData.length == 0) {
            return (BaseHook.afterSwap.selector, 0);
        }
        PoolId poolId = key_.toId();
        Market storage m = markets[poolId];
        if (!m.initialized) revert MarketNotInitialized();
        
        _updateFundingIfNeeded(poolId);
        
        Trade memory trade = abi.decode(hookData, (Trade));
        if (trade.operation == 0 || trade.operation == 1) {
            _open(poolId, trade);
        } else if (trade.operation == 2) {
            _close(poolId, trade.trader);
        } else {
            revert InvalidOperation();
        }
        return (BaseHook.afterSwap.selector, 0);
    }

    function _executeVAMMPricing(PoolId poolId, PoolKey calldata key, IPoolManager.SwapParams calldata params, Trade memory trade) internal returns (bytes4, BeforeSwapDelta, uint24) {
        uint256 markPrice = _markPrice(poolId);
        BeforeSwapDelta delta = _executeVAMMSwap(key, params, markPrice, trade);
        return (BaseHook.beforeSwap.selector, delta, 0);
    }
    
    function _executeVAMMPricingForClose(PoolId poolId, PoolKey calldata key, IPoolManager.SwapParams calldata params, Trade memory trade) internal returns (bytes4, BeforeSwapDelta, uint24) {
        PrivatePosition storage p = positions[poolId][trade.trader];
        if (!p.exists) revert PositionMissing();
        
        uint256 markPrice = _markPrice(poolId);
        BeforeSwapDelta delta = _executeVAMMSwapForClose(key, params, markPrice, poolId, trade.trader);
        return (BaseHook.beforeSwap.selector, delta, 0);
    }
    
    function _executeVAMMSwap(PoolKey calldata key, IPoolManager.SwapParams calldata params, uint256 markPrice, Trade memory trade) internal returns (BeforeSwapDelta) {
        bool exactInput = params.amountSpecified < 0;
        bool zeroForOne = params.zeroForOne;
        bool isLong = trade.operation == 0;
        
        (Currency inputCurrency, Currency outputCurrency) = zeroForOne 
            ? (key.currency0, key.currency1)
            : (key.currency1, key.currency0);
        
        uint256 inputAmount;
        uint256 outputAmount;
        
        if (exactInput) {
            inputAmount = uint256(-params.amountSpecified);
            if (isLong) {
                outputAmount = (inputAmount * markPrice) / 1e30;
            } else {
                outputAmount = (inputAmount * 1e30) / markPrice;
            }
        } else {
            outputAmount = uint256(params.amountSpecified);
            if (isLong) {
                inputAmount = (outputAmount * 1e30) / markPrice;
            } else {
                inputAmount = (outputAmount * markPrice) / 1e30;
            }
        }
        
        poolManager.take(inputCurrency, address(this), inputAmount);
        _settleCurrency(outputCurrency, outputAmount);
        
        if (exactInput) {
            return toBeforeSwapDelta(int128(-int256(inputAmount)), int128(int256(outputAmount)));
        } else {
            return toBeforeSwapDelta(-int128(int256(inputAmount)), int128(int256(outputAmount)));
        }
    }
    
    function _executeVAMMSwapForClose(PoolKey calldata key, IPoolManager.SwapParams calldata params, uint256 markPrice, PoolId poolId, address trader) internal returns (BeforeSwapDelta) {
        PrivatePosition storage p = positions[poolId][trader];
        bool zeroForOne = params.zeroForOne;
        bool isLong = p.isLongPlaintext;
        
        (Currency inputCurrency, Currency outputCurrency) = zeroForOne 
            ? (key.currency0, key.currency1)
            : (key.currency1, key.currency0);
        
        uint256 positionSize = p.sizePlaintext;
        uint256 notional = (positionSize * markPrice) / 1e18;
        
        uint256 inputAmount;
        uint256 outputAmount;
        
        if (isLong) {
            inputAmount = notional / 1e12;
            outputAmount = positionSize;
        } else {
            inputAmount = positionSize;
            outputAmount = notional / 1e12;
        }
        
        poolManager.take(inputCurrency, address(this), inputAmount);
        _settleCurrency(outputCurrency, outputAmount);
        
        return toBeforeSwapDelta(-int128(int256(inputAmount)), int128(int256(outputAmount)));
    }
    
    function _settleCurrency(Currency currency, uint256 amount) internal {
        if (amount == 0) return;
        
        if (currency.isAddressZero()) {
            poolManager.settle{value: amount}();
        } else {
            poolManager.sync(currency);
            IERC20(Currency.unwrap(currency)).safeTransfer(address(poolManager), amount);
            poolManager.settle();
        }
    }
    
    function _open(PoolId poolId, Trade memory trade) internal {
        if (positions[poolId][trade.trader].exists) revert PositionExists();
        if (trade.size == 0 || trade.margin == 0) revert InvalidOperation();
        if (trade.trader != msg.sender) revert InvalidOperation();
        
        _validateMargin(trade.size, trade.margin, poolId);
        
        if (lockedMargin[trade.trader] < trade.margin) {
            uint256 needed = trade.margin - lockedMargin[trade.trader];
            quoteToken.safeTransferFrom(trade.trader, address(this), needed);
            lockedMargin[trade.trader] += needed;
        }
        
        PrivatePosition storage p = positions[poolId][trade.trader];
        
        euint128 encSize = FHE.asEuint128(uint128(trade.size));
        euint128 encMargin = FHE.asEuint128(uint128(trade.margin));
        ebool encIsLong = FHE.asEbool(trade.operation == 0);
        
        p.size = encSize;
        p.margin = encMargin;
        p.isLong = encIsLong;
        p.sizePlaintext = trade.size;
        p.isLongPlaintext = trade.operation == 0;
        p.exists = true;
        
        FHE.allowThis(encSize);
        FHE.allowThis(encMargin);
        FHE.allowThis(encIsLong);
        FHE.allowSender(encSize);
        FHE.allowSender(encMargin);
        FHE.allowSender(encIsLong);
        
        Market storage m = markets[poolId];
        uint256 entryPrice = _markPrice(poolId);
        entryPrices[poolId][trade.trader] = entryPrice;
        uint256 notional = (trade.size * entryPrice) / 1e18;
        bool isLong = trade.operation == 0;
        
        EncryptedDeltas storage deltas = encryptedDeltas[poolId];
        
        if (isLong) {
            euint128 quoteDelta = FHE.asEuint128(uint128(notional / 1e12));
            euint128 newQuoteIncrease = FHE.add(deltas.quoteDeltaIncrease, quoteDelta);
            deltas.quoteDeltaIncrease = newQuoteIncrease;
            FHE.allowThis(newQuoteIncrease);
        } else {
            euint128 baseDelta = FHE.asEuint128(uint128(trade.size));
            euint128 newBaseIncrease = FHE.add(deltas.baseDeltaIncrease, baseDelta);
            deltas.baseDeltaIncrease = newBaseIncrease;
            FHE.allowThis(newBaseIncrease);
        }
        
        emit PositionOpened(poolId, trade.trader);
    }
    
    function _validateMargin(uint256 size, uint256 margin, PoolId poolId) internal view {
        if (margin < MIN_MARGIN) revert InsufficientMargin();
        uint256 markPrice = _markPrice(poolId);
        uint256 notional = (size * markPrice) / 1e18;
        notional = notional / 1e12;
        uint256 requiredMargin = (notional * 1e18) / MAX_LEVERAGE;
        if (margin < requiredMargin) revert InsufficientMargin();
    }

    function _close(PoolId poolId, address trader) internal {
        PrivatePosition storage p = positions[poolId][trader];
        if (!p.exists) revert PositionMissing();
        if (trader != msg.sender) revert InvalidOperation();
        
        FHE.decrypt(p.size);
        FHE.decrypt(p.margin);
        FHE.decrypt(p.isLong);
        
        decryptionRequests[poolId][trader] = DecryptionRequest({
            sizeHandle: p.size,
            marginHandle: p.margin,
            isLongHandle: p.isLong,
            requested: true
        });
        
        emit DecryptionRequested(poolId, trader);
        emit PositionClosed(poolId, trader);
        
        delete positions[poolId][trader];
    }
    
    function updateVirtualReservesAfterClose(PoolId poolId, address trader) external {
        require(trader == msg.sender, "Unauthorized");
        DecryptionRequest memory request = decryptionRequests[poolId][trader];
        require(request.requested, "No decryption requested");
        
        (uint128 sizeValue, bool sizeReady) = FHE.getDecryptResultSafe(request.sizeHandle);
        (uint128 marginValue, bool marginReady) = FHE.getDecryptResultSafe(request.marginHandle);
        (bool isLongValue, bool isLongReady) = FHE.getDecryptResultSafe(request.isLongHandle);
        require(sizeReady && marginReady && isLongReady, "Decryption not ready");
        
        uint256 exitPrice = _markPrice(poolId);
        uint256 entryPrice = _getEntryPrice(poolId, trader);
        int256 pnl = _calculatePnL(sizeValue, marginValue, isLongValue, entryPrice, exitPrice);
        
        int256 marginWithPnL = int256(uint256(marginValue)) + pnl;
        uint256 marginToReturn = marginWithPnL > 0 ? uint256(marginWithPnL) : 0;
        if (marginToReturn > lockedMargin[trader]) {
            marginToReturn = lockedMargin[trader];
        }
        
        if (marginToReturn > 0) {
            lockedMargin[trader] -= marginToReturn;
            quoteToken.safeTransfer(trader, marginToReturn);
        }
        
        EncryptedDeltas storage deltas = encryptedDeltas[poolId];
        uint256 notional = (uint256(sizeValue) * exitPrice) / 1e18;
        
        if (isLongValue) {
            euint128 quoteDelta = FHE.asEuint128(uint128(notional / 1e12));
            euint128 newQuoteDecrease = FHE.add(deltas.quoteDeltaDecrease, quoteDelta);
            deltas.quoteDeltaDecrease = newQuoteDecrease;
            FHE.allowThis(newQuoteDecrease);
        } else {
            euint128 baseDelta = FHE.asEuint128(uint128(sizeValue));
            euint128 newBaseDecrease = FHE.add(deltas.baseDeltaDecrease, baseDelta);
            deltas.baseDeltaDecrease = newBaseDecrease;
            FHE.allowThis(newBaseDecrease);
        }
        
        delete decryptionRequests[poolId][trader];
    }
    
    mapping(PoolId => mapping(address => uint256)) private entryPrices;
    
    function _getEntryPrice(PoolId poolId, address trader) internal view returns (uint256) {
        uint256 entry = entryPrices[poolId][trader];
        return entry > 0 ? entry : _markPrice(poolId);
    }
    
    function _calculatePnL(uint128 size, uint128 margin, bool isLong, uint256 entryPrice, uint256 exitPrice) internal pure returns (int256) {
        uint256 notional = (uint256(size) * entryPrice) / 1e18;
        int256 priceDelta = isLong 
            ? int256(exitPrice) - int256(entryPrice)
            : int256(entryPrice) - int256(exitPrice);
        int256 pnl = (int256(notional) * priceDelta) / int256(entryPrice);
        return pnl / 1e12;
    }
    
    function requestSnapshotDecryption(PoolId poolId) external onlyOwner {
        require(!snapshotRequests[poolId].requested, "Snapshot already requested");
        EncryptedDeltas storage deltas = encryptedDeltas[poolId];
        require(deltas.initialized, "Market not initialized");
        
        FHE.decrypt(deltas.baseDeltaIncrease);
        FHE.decrypt(deltas.baseDeltaDecrease);
        FHE.decrypt(deltas.quoteDeltaIncrease);
        FHE.decrypt(deltas.quoteDeltaDecrease);
        
        snapshotRequests[poolId] = SnapshotDecryptionRequest({
            baseDeltaIncreaseHandle: deltas.baseDeltaIncrease,
            baseDeltaDecreaseHandle: deltas.baseDeltaDecrease,
            quoteDeltaIncreaseHandle: deltas.quoteDeltaIncrease,
            quoteDeltaDecreaseHandle: deltas.quoteDeltaDecrease,
            requested: true
        });
        
        emit SnapshotDecryptionRequested(poolId);
    }
    
    function updateSnapshot(PoolId poolId) external {
        SnapshotDecryptionRequest memory request = snapshotRequests[poolId];
        require(request.requested, "No snapshot requested");
        
        (uint128 baseIncrease, bool baseIncReady) = FHE.getDecryptResultSafe(request.baseDeltaIncreaseHandle);
        (uint128 baseDecrease, bool baseDecReady) = FHE.getDecryptResultSafe(request.baseDeltaDecreaseHandle);
        (uint128 quoteIncrease, bool quoteIncReady) = FHE.getDecryptResultSafe(request.quoteDeltaIncreaseHandle);
        (uint128 quoteDecrease, bool quoteDecReady) = FHE.getDecryptResultSafe(request.quoteDeltaDecreaseHandle);
        require(baseIncReady && baseDecReady && quoteIncReady && quoteDecReady, "Decryption not ready");
        
        Market storage m = markets[poolId];
        
        int256 netBaseDelta = int256(uint256(baseIncrease)) - int256(uint256(baseDecrease));
        int256 netQuoteDelta = int256(uint256(quoteIncrease)) - int256(uint256(quoteDecrease));
        
        if (netBaseDelta != 0) {
            if (netBaseDelta > 0) {
                m.virtualBase += uint256(netBaseDelta);
            } else {
                if (m.virtualBase > uint256(-netBaseDelta)) {
                    m.virtualBase -= uint256(-netBaseDelta);
                }
            }
            m.virtualQuote = m.k / m.virtualBase;
        } else if (netQuoteDelta != 0) {
            if (netQuoteDelta > 0) {
                m.virtualQuote += uint256(netQuoteDelta);
            } else {
                if (m.virtualQuote > uint256(-netQuoteDelta)) {
                    m.virtualQuote -= uint256(-netQuoteDelta);
                }
            }
            m.virtualBase = m.k / m.virtualQuote;
        }
        
        m.lastSnapshotTime = block.timestamp;
        
        euint128 zero = FHE.asEuint128(0);
        encryptedDeltas[poolId].baseDeltaIncrease = zero;
        encryptedDeltas[poolId].baseDeltaDecrease = zero;
        encryptedDeltas[poolId].quoteDeltaIncrease = zero;
        encryptedDeltas[poolId].quoteDeltaDecrease = zero;
        FHE.allowThis(zero);
        
        emit SnapshotUpdated(poolId, m.virtualBase, m.virtualQuote);
        emit VirtualReservesUpdated(poolId, m.virtualBase, m.virtualQuote);
        delete snapshotRequests[poolId];
    }
    
    function isSnapshotReady(PoolId poolId) external view returns (bool requested, bool ready) {
        SnapshotDecryptionRequest memory request = snapshotRequests[poolId];
        if (!request.requested) {
            return (false, false);
        }
        
        (, bool baseIncReady) = FHE.getDecryptResultSafe(request.baseDeltaIncreaseHandle);
        (, bool baseDecReady) = FHE.getDecryptResultSafe(request.baseDeltaDecreaseHandle);
        (, bool quoteIncReady) = FHE.getDecryptResultSafe(request.quoteDeltaIncreaseHandle);
        (, bool quoteDecReady) = FHE.getDecryptResultSafe(request.quoteDeltaDecreaseHandle);
        return (true, baseIncReady && baseDecReady && quoteIncReady && quoteDecReady);
    }
    
    function shouldUpdateSnapshot(PoolId poolId) external view returns (bool) {
        Market storage m = markets[poolId];
        return block.timestamp >= m.lastSnapshotTime + SNAPSHOT_INTERVAL;
    }
    
    function getDecryptedPosition(PoolId poolId, address trader)
        external
        view
        returns (uint128 size, uint128 margin, bool isLong, bool ready)
    {
        require(trader == msg.sender, "Unauthorized");
        DecryptionRequest memory request = decryptionRequests[poolId][trader];
        require(request.requested, "No decryption requested");
        
        (uint128 sizeValue, bool sizeReady) = FHE.getDecryptResultSafe(request.sizeHandle);
        (uint128 marginValue, bool marginReady) = FHE.getDecryptResultSafe(request.marginHandle);
        (bool isLongValue, bool isLongReady) = FHE.getDecryptResultSafe(request.isLongHandle);
        
        ready = sizeReady && marginReady && isLongReady;
        if (ready) {
            return (sizeValue, marginValue, isLongValue, true);
        }
        return (0, 0, false, false);
    }

    function _markPrice(PoolId poolId) internal view returns (uint256) {
        Market storage m = markets[poolId];
        if (!m.initialized || m.virtualBase == 0) return INITIAL_PRICE;
        return (m.virtualQuote * 1e30) / m.virtualBase;
    }

    function getMarkPrice(PoolId poolId) external view returns (uint256) {
        return _markPrice(poolId);
    }

    function getPositionInfo(PoolId poolId, address trader) external view returns (bool exists) {
        PrivatePosition storage p = positions[poolId][trader];
        return p.exists;
    }

    function testOpenPosition(PoolId poolId, Trade calldata trade) external {
        if (!markets[poolId].initialized) revert MarketNotInitialized();
        _open(poolId, trade);
    }

    function testClosePosition(PoolId poolId, address trader) external {
        if (!markets[poolId].initialized) revert MarketNotInitialized();
        _close(poolId, trader);
    }

    function setOwner(address newOwner) external onlyOwner {
        owner = newOwner;
    }
    
    function _updateFundingIfNeeded(PoolId poolId) internal {
        Market storage m = markets[poolId];
        if (block.timestamp >= m.lastFundingTime + FUNDING_INTERVAL) {
            int256 fundingRate = _calculateFundingRate(poolId);
            m.globalFundingIndex += fundingRate;
            m.lastFundingTime = block.timestamp;
            emit FundingIndexUpdated(poolId, m.globalFundingIndex);
        }
    }
    
    function _calculateFundingRate(PoolId poolId) internal view returns (int256) {
        Market storage m = markets[poolId];
        uint256 markPrice = _markPrice(poolId);
        uint256 spotPrice = INITIAL_PRICE;
        int256 premium = int256(markPrice) - int256(spotPrice);
        return premium / 8760;
    }
    
    function pokeFunding(PoolId poolId) external {
        _updateFundingIfNeeded(poolId);
    }
    
    function getFundingIndex(PoolId poolId) external view returns (int256) {
        return markets[poolId].globalFundingIndex;
    }
}

