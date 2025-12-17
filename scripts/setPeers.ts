import { readFileSync } from "fs";
import path from "path";
import { ethers, deployments, network } from "hardhat";

type PeerConfig = {
    localName: string;
    peerName: string;
    peerEid: number;
    peerNetworkFolder: string;
};

const CONFIGS: Record<string, PeerConfig> = {
    bnb: {
        localName: "GBlueArbBNB",
        peerName: "GBlueArbAbstract",
        peerEid: 30324,
        peerNetworkFolder: "abstract",
    },
    bsc: {
        localName: "GBlueArbBNB",
        peerName: "GBlueArbAbstract",
        peerEid: 30324,
        peerNetworkFolder: "abstract",
    },
    abstract: {
        localName: "GBlueArbAbstract",
        peerName: "GBlueArbBNB",
        peerEid: 30102,
        peerNetworkFolder: "bsc",
    },
};

function loadPeerAddress(peerNetwork: string, contractName: string): string {
    const filePath = path.join(__dirname, "..", "deployments", peerNetwork, `${contractName}.json`);
    const json = JSON.parse(readFileSync(filePath, "utf8"));
    if (!json.address) throw new Error(`No address in ${filePath}`);
    return json.address;
}

async function main() {
    const net = network.name.toLowerCase();
    const cfg = CONFIGS[net];
    if (!cfg) {
        throw new Error(`Unsupported network ${network.name}. Expected one of: ${Object.keys(CONFIGS).join(", ")}`);
    }

    const [signer] = await ethers.getSigners();
    const deployment = await deployments.get(cfg.localName);
    const local = await ethers.getContractAt(cfg.localName, deployment.address, signer);

    const peerAddress = loadPeerAddress(cfg.peerNetworkFolder, cfg.peerName);
    const tx = await local.functions["setPeer(uint32,address)"](cfg.peerEid, peerAddress);
    console.log(
        `Network ${network.name}: setPeer(${cfg.peerEid}, ${peerAddress}) on ${cfg.localName} at ${deployment.address}, tx ${tx.hash}`
    );
    await tx.wait();
    console.log("Done");
}

main().catch((err) => {
    console.error(err);
    process.exit(1);
});
