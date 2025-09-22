import { loadFixture } from "@nomicfoundation/hardhat-network-helpers";
import { expect } from "chai";
import { ethers, network } from "hardhat";

// Run 'npx hardhat compile' for this to import
import { abi as abiFlashLoan } from "../artifacts/contracts/FlashLoan.sol/FlashLoan.json";

// --- Replace this with a real USDC whale on Celo when running against a mainnet fork ---
// You can find holders via Celoscan and pick an address with large USDC balance to impersonate.
const WHALE_ADDR_USDC = "REPLACE_WITH_USDC_WHALE_ADDR";

// ONLY USE IF ALREADY DEPLOYED - otherwise leave blank
const FLASH_CONTRACT = "";

// Celo token addresses (from Celo docs)
const USDC = "0xcebA9300f2b948710d2653dD7B07f33A8B32118C";
const USDT = "0x48065fbBE25f71C9282ddf5e1cD6D6A887483D5e";

// Other test defaults
const exchRoute = [1, 0, 0]; // example: swap1 via V3, swap2 via V2, swap3 via V2
const v3Fee = 500; // fee tier (adjust to the real pool fee: 100, 500, 3000, etc.)
const path = [USDT, USDC]; // example two-step path for the swaps
const payContractAmount = "50"; // amount used to seed contract (human units, decimals handled below)

// Token selection (which token we will borrow in test)
const BORROW_TOKEN = USDC;

describe("Celo Flashloan (USDC/USDT)", function () {
  async function create_whale() {
    const provider = ethers.provider;

    // Ensure the whale address has CELO (native) balance for paying tx gas in forked environment
    const whaleBalance = await provider.getBalance(WHALE_ADDR_USDC);
    if (whaleBalance.isZero()) {
      console.log(
        "Whale address has zero CELO balance. Make sure you're forking mainnet and selected a correct whale address."
      );
    }
    expect(whaleBalance).not.equal("0");

    // Impersonate the USDC whale
    await network.provider.request({
      method: "hardhat_impersonateAccount",
      params: [WHALE_ADDR_USDC],
    });
    const whaleWallet = ethers.provider.getSigner(WHALE_ADDR_USDC);
    expect(await whaleWallet.getBalance()).not.equal("0");

    // Ensure USDC balance > 0
    const erc20Abi = [
      "function balanceOf(address _owner) view returns (uint256)",
      "function decimals() view returns (uint8)",
    ];
    const contractUsdc = new ethers.Contract(BORROW_TOKEN, erc20Abi, provider);
    const balanceUsdc = await contractUsdc.balanceOf(WHALE_ADDR_USDC);

    if (balanceUsdc.isZero()) {
      console.log("Whale address has zero USDC. Replace WHALE_ADDR_USDC with another address that holds USDC on Celo mainnet.");
    }
    expect(balanceUsdc).not.equal("0");

    return { whaleWallet, contractUsdc };
  }

  describe("Deployment & Flashloan", function () {
    it("Should perform a FlashLoan using Uniswap V3 style callback on Celo", async function () {
      // Impersonate whale and get provider objects
      let { whaleWallet, contractUsdc } = await loadFixture(create_whale);

      // Deploy contract (constructor expects fee tier only)
      const FlashLoan = await ethers.getContractFactory("FlashLoanCelo");
      let flashloan = await FlashLoan.deploy(v3Fee); // pass fee-tier for pool lookup
      await flashloan.deployed();
      console.log("FlashLoanCelo Contract Deployed: \t", flashloan.address);

      // pick the contract address to use (deployed or pre-deployed)
      let flashAddress = FLASH_CONTRACT.length > 0 ? FLASH_CONTRACT : flashloan.address;

      // Query decimals to create the correct unit amounts
      const decimalsBN = await contractUsdc.decimals();
      const decimals = Number(decimalsBN.toString());
      const seedAmount = ethers.utils.parseUnits(payContractAmount, decimals);

      // Seed the flashloan contract with some USDC from the whale so that even if something goes wrong the contract has funds to repay
      const erc20AbiTransfer = [
        "function transfer(address _to, uint256 _value) public returns (bool)",
        "function balanceOf(address _owner) view returns (uint256)",
        "function decimals() view returns (uint8)",
      ];
      const contractUsdcFromWhale = new ethers.Contract(BORROW_TOKEN, erc20AbiTransfer, whaleWallet);

      const txTfer = await contractUsdcFromWhale.transfer(flashAddress, seedAmount);
      const receiptTfer = await txTfer.wait();
      expect(receiptTfer.status).to.eql(1);

      // Print balances for debugging
      const contractBal = await contractUsdcFromWhale.balanceOf(flashloan.address);
      console.log("Flash Contract USDC Balance: \t", contractBal.toString());
      const whaleBal = await contractUsdcFromWhale.balanceOf(WHALE_ADDR_USDC);
      console.log("Whale USDC Balance: \t\t", whaleBal.toString());

      // Initialize flash loan params (borrow a small amount)
      const amountBorrow = ethers.utils.parseUnits("30", decimals); // 30 USDC (adjust as needed)
      const tokenPath = path;
      const routing = exchRoute;

      // Connect to the flashloan contract with the whale signer (so it will pay gas)
      const contractFlashLoan = new ethers.Contract(flashAddress, abiFlashLoan, whaleWallet);

      // Call flashloanRequest:
      const txFlashLoan = await contractFlashLoan.flashloanRequest(
        tokenPath,
        amountBorrow, // amount0 (USDC) - for this contract we passed amount0/amount1 usage depending on pool
        0, // amount1 (USDT) - keep one zero depending on how your contract expects borrowed token ordering
        v3Fee,
        routing
      );

      const txFlashLoanReceipt = await txFlashLoan.wait();
      expect(txFlashLoanReceipt.status).to.eql(1);

      // Print closing USDC balance for whale
      const closingWhaleBal = await contractUsdcFromWhale.balanceOf(WHALE_ADDR_USDC);
      console.log("Wallet USDC After Tx: ", closingWhaleBal.toString());
    });
  });
});
