import { ethers, deployments, network } from "hardhat";

// Hardcoded test params
const USDC_AMOUNT = "0.96"; // in whole tokens
const NATIVE_FEE = "0.0005"; // native value to send with the tx
const MIN_GBLUE_OUT = "0"; // set a real slippage value if desired in WEI
const MIN_USDC_OUT = "1000000000000000000"; // destination-chain USDC min-out (use destination decimals)
const MODE = 1; // ExecutionMode.FORCE_EXECUTE

type ChainConfig = {
    contractName: string;
    usdc: string;
    usdcDecimals: number;
    destUsdcDecimals: number;
};

const CONFIGS: Record<string, ChainConfig> = {
    bsc: {
        contractName: "GBlueArbBNB",
        usdc: "0x8AC76a51cc950d9822D68b83fE1Ad97B32Cd580d",
        usdcDecimals: 18,
        destUsdcDecimals: 6,
    },
    abstract: {
        contractName: "GBlueArbAbstract",
        usdc: "0x84A71ccD554Cc1b02749b35d22F684CC8ec987e1",
        usdcDecimals: 6,
        destUsdcDecimals: 18,
    },
};

async function main() {
    const net = network.name.toLowerCase();
    const cfg = CONFIGS[net];
    if (!cfg) throw new Error(`Unsupported network ${network.name}. Expected one of: ${Object.keys(CONFIGS).join(", ")}`);

    const [signer] = await ethers.getSigners();
    const deployment = await deployments.get(cfg.contractName);
    const arb = await ethers.getContractAt(cfg.contractName, deployment.address, signer);
    const usdc = await ethers.getContractAt("IERC20", cfg.usdc, signer);

    const amount = ethers.utils.parseUnits(USDC_AMOUNT, cfg.usdcDecimals);
    const minGBlueOut = MIN_GBLUE_OUT; // gBLUE is 18 decimals
    const minUsdcOut = ethers.utils.parseUnits(MIN_USDC_OUT, cfg.destUsdcDecimals);
    const nativeFee = ethers.utils.parseEther(NATIVE_FEE);

    const allowance = await usdc.allowance(signer.address, arb.address);
    console.log(`Current allowance: ${allowance.toString()}`);


    const approveTx = await usdc.approve(arb.address, amount);
    console.log(`Approve tx: ${approveTx.hash}`);
    await approveTx.wait();

    console.log(`Calling initiateArb on ${cfg.contractName} at ${arb.address} for ${USDC_AMOUNT} USDC`);
    const tx = await arb.initiateArb(amount, minGBlueOut, minUsdcOut, MODE, { value: nativeFee });
    console.log(`initiateArb tx: ${tx.hash}`);
    await tx.wait();
    console.log("Done");
}

main().catch((err) => {
    console.error(err);
    process.exit(1);
});
