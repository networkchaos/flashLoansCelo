import type { HardhatUserConfig } from "hardhat/config";
import "@nomicfoundation/hardhat-toolbox";
import dotenv from "dotenv";

dotenv.config();

const testnetProviderUrl = process.env.TEST_PROVIDER_URL || "";
const mainnetProviderUrl = process.env.MAINNET_PROVIDER_URL || "";
const privateKey = process.env.PRIVATE_KEY || "";

console.log("Testnet Provider URL:", testnetProviderUrl);

const config: HardhatUserConfig = {
  solidity: {
    compilers: [
      {
        version: "0.8.18",
  }, {
    version: "0.8.13",
  }
],

  },
  networks: {
    hardhat: {
      forking: {
        url: testnetProviderUrl,
      }
    },
    mainnet: {
      url: mainnetProviderUrl,
      accounts: privateKey ? [privateKey] : [],
      chainId: 42220,
    },
    alfajores: {
      url: testnetProviderUrl,
      accounts: privateKey ? [privateKey] : [],
      chainId: 44787,
    },
  },
};

export default config;
