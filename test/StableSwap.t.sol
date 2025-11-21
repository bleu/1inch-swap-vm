// SPDX-License-Identifier: LicenseRef-Degensoft-SwapVM-1.1
pragma solidity 0.8.30;

/// @custom:license-url https://github.com/1inch/swap-vm/blob/main/LICENSES/SwapVM-1.1.txt
/// @custom:copyright © 2025 Degensoft Ltd

import { Test } from "forge-std/Test.sol";
import { console } from "forge-std/console.sol";
import { ERC20 } from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

import { Aqua } from "@1inch/aqua/src/Aqua.sol";

import { dynamic } from "./utils/Dynamic.sol";

import { SwapVM, ISwapVM } from "../src/SwapVM.sol";
import { SwapVMRouter } from "../src/routers/SwapVMRouter.sol";
import { MakerTraitsLib } from "../src/libs/MakerTraits.sol";
import { TakerTraitsLib } from "../src/libs/TakerTraits.sol";
import { OpcodesDebug } from "../src/opcodes/OpcodesDebug.sol";
import { Balances, BalancesArgsBuilder } from "../src/instructions/Balances.sol";
import { StableSwap, StableSwapArgsBuilder } from "../src/instructions/StableSwap.sol";
import { StableMath } from "../src/libs/math/StableMath.sol";
import { Extruction } from "../src/instructions/Extruction.sol";
import { Controls, ControlsArgsBuilder } from "../src/instructions/Controls.sol";

import { ITakerCallbacks } from "../src/interfaces/ITakerCallbacks.sol";
import { Program, ProgramBuilder } from "./utils/ProgramBuilder.sol";

// Simple mock token for testing
contract MockToken is ERC20 {
    constructor(string memory name, string memory symbol) ERC20(name, symbol) {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

// Mock token with custom decimals
contract MockTokenWithDecimals is ERC20 {
    uint8 private _decimals;

    constructor(string memory name, string memory symbol, uint8 decimals_) ERC20(name, symbol) {
        _decimals = decimals_;
    }

    function decimals() public view virtual override returns (uint8) {
        return _decimals;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

contract MockTaker is ITakerCallbacks {
    Aqua public immutable AQUA;
    SwapVM public immutable swapVM;

    address public immutable owner;

    modifier onlyOwner() {
        require(msg.sender == owner, "Not the owner");
        _;
    }

    modifier onlySwapVM() {
        require(msg.sender == address(swapVM), "Not the SwapVM");
        _;
    }

    constructor(Aqua aqua, SwapVM swapVM_, address owner_) {
        AQUA = aqua;
        swapVM = swapVM_;
        owner = owner_;
    }

    function swap(
        ISwapVM.Order calldata order,
        address tokenIn,
        address tokenOut,
        uint256 amount,
        bytes calldata takerTraitsAndData
    ) public onlyOwner returns (uint256 amountIn, uint256 amountOut) {
        (amountIn, amountOut,) = swapVM.swap(
            order,
            tokenIn,
            tokenOut,
            amount,
            takerTraitsAndData
        );
    }

    function preTransferInCallback(
        address maker,
        address /* taker */,
        address tokenIn,
        address /* tokenOut */,
        uint256 amountIn,
        uint256 /* amountOut */,
        bytes32 orderHash,
        bytes calldata /* takerData */
    ) external onlySwapVM {
        ERC20(tokenIn).approve(address(AQUA), amountIn);
        AQUA.push(maker, address(swapVM), orderHash, tokenIn, amountIn);
    }

    function preTransferOutCallback(
        address /* maker */,
        address /* taker */,
        address /* tokenIn */,
        address /* tokenOut */,
        uint256 /* amountIn */,
        uint256 /* amountOut */,
        bytes32 /* orderHash */,
        bytes calldata /* takerData */
    ) external onlySwapVM {
        // Custom exchange rate validation can be implemented here
    }
}

contract StableSwapTest is Test, OpcodesDebug {
    using ProgramBuilder for Program;

    Aqua public immutable aqua = new Aqua();

    constructor() OpcodesDebug(address(aqua)) {}

    SwapVMRouter public swapVM;
    StableSwap public stableSwap;
    MockToken public tokenA;
    MockToken public tokenB;

    address public maker;
    MockTaker public taker;

    function setUp() public {
        // Setup maker
        maker = makeAddr("maker");

        // Deploy custom SwapVM router with Aqua
        swapVM = new SwapVMRouter(address(aqua), "SwapVM", "1.0.0");

        // Deploy MockTaker
        taker = new MockTaker(aqua, swapVM, address(this));

        // Deploy StableSwap as an Extruction target
        stableSwap = new StableSwap();

        // Deploy mock tokens (stablecoins)
        tokenA = new MockToken("USD Coin", "USDC");
        tokenB = new MockToken("Dai Stablecoin", "DAI");

        // Setup initial balances
        tokenA.mint(maker, 1_000_000e18);
        tokenB.mint(maker, 1_000_000e18);
        tokenB.mint(address(taker), 1_000_000e18);

        // Approve SwapVM and Aqua to spend tokens
        vm.prank(maker);
        tokenA.approve(address(aqua), type(uint256).max);
        vm.prank(maker);
        tokenB.approve(address(aqua), type(uint256).max);
    }

    function test_StableSwapExactIn() public {
        // === Setup ===
        // Maker has 100,000 USDC and 100,000 DAI (1:1 ratio, typical for stables)
        uint256 makerBalanceA = 100_000e18; // USDC
        uint256 makerBalanceB = 100_000e18; // DAI
        // Amplification of 100 (scaled by AMP_PRECISION=1000) = 100*1000 = 100000
        uint256 amplificationParameter = 100 * 1000; // A = 100

        // === Build Program ===
        // Note: When using Aqua, balances are loaded automatically from Aqua storage
        // so we don't need Balances._staticBalancesXD instruction
        Program memory p = ProgramBuilder.init(_opcodes());
        bytes memory programBytes = bytes.concat(
            p.build(Extruction._extruction,
                StableSwapArgsBuilder.build(address(stableSwap), amplificationParameter)),
            p.build(Controls._salt,
                ControlsArgsBuilder.buildSalt(0x1235))
        );

        // === Create Order ===
        ISwapVM.Order memory order = MakerTraitsLib.build(MakerTraitsLib.Args({
            maker: maker,
            shouldUnwrapWeth: false,
            useAquaInsteadOfSignature: true,
            allowZeroAmountIn: false,
            receiver: address(0), // (0 = maker)
            hasPreTransferInHook: false,
            hasPostTransferInHook: false,
            hasPreTransferOutHook: false,
            hasPostTransferOutHook: false,
            preTransferInTarget: address(0),
            preTransferInData: "",
            postTransferInTarget: address(0),
            postTransferInData: "",
            preTransferOutTarget: address(0),
            preTransferOutData: "",
            postTransferOutTarget: address(0),
            postTransferOutData: "",
            program: programBytes
        }));

        bytes32 orderHash = swapVM.hash(order);

        // === Ship Strategy to Aqua ===
        vm.prank(maker);
        bytes32 strategyHash = aqua.ship(
            address(swapVM),
            abi.encode(order),
            dynamic([address(tokenA), address(tokenB)]),
            dynamic([makerBalanceA, makerBalanceB])
        );
        assertEq(strategyHash, orderHash, "Strategy hash mismatch");

        // === Execute Swap ===
        // Taker swaps 1,000 DAI for USDC (exact in)
        uint256 amountIn = 1_000e18;
        bytes memory takerData = TakerTraitsLib.build(TakerTraitsLib.Args({
            taker: address(taker),
            isExactIn: true,
            shouldUnwrapWeth: false,
            isStrictThresholdAmount: false,
            isFirstTransferFromTaker: false,
            useTransferFromAndAquaPush: false,
            threshold: abi.encodePacked(uint256(0)), // minimum amount out
            to: address(0), // 0 = taker
            hasPreTransferInCallback: true,
            hasPreTransferOutCallback: false,
            preTransferInHookData: "",
            postTransferInHookData: "",
            preTransferOutHookData: "",
            postTransferOutHookData: "",
            preTransferInCallbackData: "",
            preTransferOutCallbackData: "",
            instructionsArgs: "",
            signature: ""
        }));

        uint256 takerBalanceABefore = tokenA.balanceOf(address(taker));
        uint256 takerBalanceBBefore = tokenB.balanceOf(address(taker));

        (uint256 actualAmountIn, uint256 actualAmountOut) = taker.swap(
            order,
            address(tokenB), // tokenIn (DAI)
            address(tokenA), // tokenOut (USDC)
            amountIn,        // amount of DAI to spend
            takerData
        );

        uint256 takerBalanceAAfter = tokenA.balanceOf(address(taker));
        uint256 takerBalanceBAfter = tokenB.balanceOf(address(taker));

        // === Assertions ===
        assertEq(actualAmountIn, amountIn, "Amount in should match");
        assertGt(actualAmountOut, 0, "Amount out should be positive");

        // With stable swap and high amplification, we expect close to 1:1 ratio
        // For 1,000 DAI in, we should get close to 1,000 USDC out (minus slippage)
        assertApproxEqRel(actualAmountOut, amountIn, 0.01e18, "Should be close to 1:1 ratio with low slippage");

        // Verify balances changed correctly
        assertEq(takerBalanceBAfter, takerBalanceBBefore - actualAmountIn, "Taker DAI balance should decrease");
        assertEq(takerBalanceAAfter, takerBalanceABefore + actualAmountOut, "Taker USDC balance should increase");
    }

    function test_StableSwapExactOut() public {
        // === Setup ===
        uint256 makerBalanceA = 100_000e18; // USDC
        uint256 makerBalanceB = 100_000e18; // DAI
        // Amplification of 100 (scaled by AMP_PRECISION=1000)
        uint256 amplificationParameter = 100 * 1000; // A = 100

        // === Build Program ===
        // Note: When using Aqua, balances are loaded automatically from Aqua storage
        Program memory p = ProgramBuilder.init(_opcodes());
        bytes memory programBytes = bytes.concat(
            p.build(Extruction._extruction,
                StableSwapArgsBuilder.build(address(stableSwap), amplificationParameter)),
            p.build(Controls._salt,
                ControlsArgsBuilder.buildSalt(0x1236))
        );

        // === Create Order ===
        ISwapVM.Order memory order = MakerTraitsLib.build(MakerTraitsLib.Args({
            maker: maker,
            shouldUnwrapWeth: false,
            useAquaInsteadOfSignature: true,
            allowZeroAmountIn: false,
            receiver: address(0),
            hasPreTransferInHook: false,
            hasPostTransferInHook: false,
            hasPreTransferOutHook: false,
            hasPostTransferOutHook: false,
            preTransferInTarget: address(0),
            preTransferInData: "",
            postTransferInTarget: address(0),
            postTransferInData: "",
            preTransferOutTarget: address(0),
            preTransferOutData: "",
            postTransferOutTarget: address(0),
            postTransferOutData: "",
            program: programBytes
        }));

        bytes32 orderHash = swapVM.hash(order);

        // === Ship Strategy to Aqua ===
        vm.prank(maker);
        bytes32 strategyHash = aqua.ship(
            address(swapVM),
            abi.encode(order),
            dynamic([address(tokenA), address(tokenB)]),
            dynamic([makerBalanceA, makerBalanceB])
        );
        assertEq(strategyHash, orderHash, "Strategy hash mismatch");

        // === Execute Swap ===
        // Taker wants exactly 1,000 USDC (exact out)
        uint256 amountOut = 1_000e18;
        bytes memory takerData = TakerTraitsLib.build(TakerTraitsLib.Args({
            taker: address(taker),
            isExactIn: false, // Exact out
            shouldUnwrapWeth: false,
            isStrictThresholdAmount: false,
            isFirstTransferFromTaker: false,
            useTransferFromAndAquaPush: false,
            threshold: abi.encodePacked(type(uint256).max), // maximum amount in
            to: address(0),
            hasPreTransferInCallback: true,
            hasPreTransferOutCallback: false,
            preTransferInHookData: "",
            postTransferInHookData: "",
            preTransferOutHookData: "",
            postTransferOutHookData: "",
            preTransferInCallbackData: "",
            preTransferOutCallbackData: "",
            instructionsArgs: "",
            signature: ""
        }));

        uint256 takerBalanceABefore = tokenA.balanceOf(address(taker));
        uint256 takerBalanceBBefore = tokenB.balanceOf(address(taker));

        (uint256 actualAmountIn, uint256 actualAmountOut) = taker.swap(
            order,
            address(tokenB), // tokenIn (DAI)
            address(tokenA), // tokenOut (USDC)
            amountOut,       // exact amount of USDC wanted
            takerData
        );

        uint256 takerBalanceAAfter = tokenA.balanceOf(address(taker));
        uint256 takerBalanceBAfter = tokenB.balanceOf(address(taker));

        // === Assertions ===
        assertEq(actualAmountOut, amountOut, "Amount out should match exactly");
        assertGt(actualAmountIn, 0, "Amount in should be positive");

        // Should be close to 1:1 ratio
        assertApproxEqRel(actualAmountIn, amountOut, 0.01e18, "Should be close to 1:1 ratio");

        // Verify balances changed correctly
        assertEq(takerBalanceBAfter, takerBalanceBBefore - actualAmountIn, "Taker DAI balance should decrease");
        assertEq(takerBalanceAAfter, takerBalanceABefore + actualAmountOut, "Taker USDC balance should increase");
    }


    function test_StableSwapWithDifferentDecimals() public {
        // Test with USDC (6 decimals) and DAI-like (18 decimals) tokens
        MockTokenWithDecimals usdc = new MockTokenWithDecimals("USD Coin", "USDC", 6);
        MockTokenWithDecimals dai = new MockTokenWithDecimals("Dai Stablecoin", "DAI", 18);

        // Mint tokens
        usdc.mint(maker, 1_000_000e6);  // 1M USDC (6 decimals)
        dai.mint(maker, 1_000_000e18);  // 1M DAI (18 decimals)
        dai.mint(address(taker), 1_000_000e18);

        // Approve
        vm.prank(maker);
        usdc.approve(address(aqua), type(uint256).max);
        vm.prank(maker);
        dai.approve(address(aqua), type(uint256).max);

        // Setup pool with 100k of each
        uint256 makerBalanceUSDC = 100_000e6;   // 100k USDC (6 decimals)
        uint256 makerBalanceDAI = 100_000e18;   // 100k DAI (18 decimals)
        uint256 amplificationParameter = 100 * 1000; // A = 100

        // Build program
        // Note: When using Aqua, balances are loaded automatically from Aqua storage
        Program memory p = ProgramBuilder.init(_opcodes());
        bytes memory programBytes = bytes.concat(
            p.build(Extruction._extruction,
                StableSwapArgsBuilder.build(address(stableSwap), amplificationParameter)),
            p.build(Controls._salt,
                ControlsArgsBuilder.buildSalt(0x1250))
        );

        ISwapVM.Order memory order = MakerTraitsLib.build(MakerTraitsLib.Args({
            maker: maker,
            shouldUnwrapWeth: false,
            useAquaInsteadOfSignature: true,
            allowZeroAmountIn: false,
            receiver: address(0),
            hasPreTransferInHook: false,
            hasPostTransferInHook: false,
            hasPreTransferOutHook: false,
            hasPostTransferOutHook: false,
            preTransferInTarget: address(0),
            preTransferInData: "",
            postTransferInTarget: address(0),
            postTransferInData: "",
            preTransferOutTarget: address(0),
            preTransferOutData: "",
            postTransferOutTarget: address(0),
            postTransferOutData: "",
            program: programBytes
        }));

        bytes32 orderHash = swapVM.hash(order);

        // Ship strategy to Aqua
        vm.prank(maker);
        bytes32 strategyHash = aqua.ship(
            address(swapVM),
            abi.encode(order),
            dynamic([address(usdc), address(dai)]),
            dynamic([makerBalanceUSDC, makerBalanceDAI])
        );
        assertEq(strategyHash, orderHash, "Strategy hash mismatch");

        // Taker swaps 1,000 DAI for USDC
        uint256 amountIn = 1_000e18; // 1000 DAI (18 decimals)
        bytes memory takerData = TakerTraitsLib.build(TakerTraitsLib.Args({
            taker: address(taker),
            isExactIn: true,
            shouldUnwrapWeth: false,
            isStrictThresholdAmount: false,
            isFirstTransferFromTaker: false,
            useTransferFromAndAquaPush: false,
            threshold: abi.encodePacked(uint256(0)),
            to: address(0),
            hasPreTransferInCallback: true,
            hasPreTransferOutCallback: false,
            preTransferInHookData: "",
            postTransferInHookData: "",
            preTransferOutHookData: "",
            postTransferOutHookData: "",
            preTransferInCallbackData: "",
            preTransferOutCallbackData: "",
            instructionsArgs: "",
            signature: ""
        }));

        uint256 takerUSDCBefore = usdc.balanceOf(address(taker));
        uint256 takerDAIBefore = dai.balanceOf(address(taker));

        (uint256 actualAmountIn, uint256 actualAmountOut) = taker.swap(
            order,
            address(dai),  // tokenIn (DAI, 18 decimals)
            address(usdc), // tokenOut (USDC, 6 decimals)
            amountIn,
            takerData
        );

        uint256 takerUSDCAfter = usdc.balanceOf(address(taker));
        uint256 takerDAIAfter = dai.balanceOf(address(taker));

        // Assertions
        assertEq(actualAmountIn, amountIn, "Amount in should match");
        assertGt(actualAmountOut, 0, "Amount out should be positive");

        // With 1000 DAI in, we should get close to 1000 USDC out (in 6 decimals)
        // Note: 1000 USDC = 1000e6 in 6 decimals
        assertApproxEqRel(actualAmountOut, 1_000e6, 0.01e18, "Should get close to 1000 USDC");

        // Verify balances
        assertEq(takerDAIAfter, takerDAIBefore - actualAmountIn, "Taker DAI balance should decrease");
        assertEq(takerUSDCAfter, takerUSDCBefore + actualAmountOut, "Taker USDC balance should increase");
    }

    function test_ConsecutiveSwapsMaintainStablePeg() public {
        // === Setup ===
        // Test that StableSwap maintains near 1:1 rates even with consecutive swaps creating imbalance
        // This is the key property of StableSwap - high amplification keeps rates stable
        uint256 makerBalanceA = 100_000e18; // USDC
        uint256 makerBalanceB = 100_000e18; // DAI
        uint256 amplificationParameter = 100 * 1000; // A = 100

        // === Build Program ===
        Program memory p = ProgramBuilder.init(_opcodes());
        bytes memory programBytes = bytes.concat(
            p.build(Extruction._extruction,
                StableSwapArgsBuilder.build(address(stableSwap), amplificationParameter)),
            p.build(Controls._salt,
                ControlsArgsBuilder.buildSalt(0x1260))
        );

        // === Create Order ===
        ISwapVM.Order memory order = MakerTraitsLib.build(MakerTraitsLib.Args({
            maker: maker,
            shouldUnwrapWeth: false,
            useAquaInsteadOfSignature: true,
            allowZeroAmountIn: false,
            receiver: address(0),
            hasPreTransferInHook: false,
            hasPostTransferInHook: false,
            hasPreTransferOutHook: false,
            hasPostTransferOutHook: false,
            preTransferInTarget: address(0),
            preTransferInData: "",
            postTransferInTarget: address(0),
            postTransferInData: "",
            preTransferOutTarget: address(0),
            preTransferOutData: "",
            postTransferOutTarget: address(0),
            postTransferOutData: "",
            program: programBytes
        }));

        bytes32 orderHash = swapVM.hash(order);

        // === Ship Strategy to Aqua ===
        vm.prank(maker);
        bytes32 strategyHash = aqua.ship(
            address(swapVM),
            abi.encode(order),
            dynamic([address(tokenA), address(tokenB)]),
            dynamic([makerBalanceA, makerBalanceB])
        );
        assertEq(strategyHash, orderHash, "Strategy hash mismatch");

        // === First Swap ===
        // Using 10k DAI (10% of pool) to create significant imbalance
        uint256 amountIn = 10_000e18;
        bytes memory takerData = TakerTraitsLib.build(TakerTraitsLib.Args({
            taker: address(taker),
            isExactIn: true,
            shouldUnwrapWeth: false,
            isStrictThresholdAmount: false,
            isFirstTransferFromTaker: false,
            useTransferFromAndAquaPush: false,
            threshold: abi.encodePacked(uint256(0)),
            to: address(0),
            hasPreTransferInCallback: true,
            hasPreTransferOutCallback: false,
            preTransferInHookData: "",
            postTransferInHookData: "",
            preTransferOutHookData: "",
            postTransferOutHookData: "",
            preTransferInCallbackData: "",
            preTransferOutCallbackData: "",
            instructionsArgs: "",
            signature: ""
        }));

        (, uint256 firstAmountOut) = taker.swap(
            order,
            address(tokenB), // tokenIn (DAI)
            address(tokenA), // tokenOut (USDC)
            amountIn,
            takerData
        );

        // === Second Consecutive Swap (same amount) ===
        // Pool is now imbalanced: more DAI, less USDC
        // So the second swap should give worse rate (less USDC out for same DAI in)
        (, uint256 secondAmountOut) = taker.swap(
            order,
            address(tokenB), // tokenIn (DAI)
            address(tokenA), // tokenOut (USDC)
            amountIn,
            takerData
        );

        // === Assertions ===
        assertGt(firstAmountOut, 0, "First swap should return positive amount");
        assertGt(secondAmountOut, 0, "Second swap should return positive amount");

        // StableSwap's key property: maintain near 1:1 rates even with imbalance
        // For 10k DAI in, we should get close to 10k USDC out (within 1% due to high amplification)
        assertApproxEqRel(firstAmountOut, amountIn, 0.01e18, "First swap should be close to 1:1 ratio");
        assertApproxEqRel(secondAmountOut, amountIn, 0.01e18, "Second swap should still be close to 1:1 ratio");

        // === Third Swap - should still maintain peg ===
        (, uint256 thirdAmountOut) = taker.swap(
            order,
            address(tokenB),
            address(tokenA),
            amountIn,
            takerData
        );

        // Even after three consecutive swaps creating significant imbalance,
        // StableSwap should maintain approximate 1:1 rates
        assertApproxEqRel(thirdAmountOut, amountIn, 0.015e18, "Third swap should still maintain approximate peg (within 1.5%)");
    }
}
