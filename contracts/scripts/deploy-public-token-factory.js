/**
 * Deploy TPIXPublicTokenFactory — self-service ERC-20 creation (users pay a TPIX fee) on TPIX Chain (4289)
 *
 * PREPARED, NOT RUN. The owner runs it with their own key; this script never reads or stores a key
 * (hardhat.config.js reads DEPLOYER_KEY from the environment for --network tpix).
 *
 * Usage:
 *   cd contracts
 *   node scripts/check-deployable.js                       (confirm the chain accepts london bytecode)
 *   npx hardhat run scripts/deploy-public-token-factory.js            (dry run on the local network)
 *   DEPLOYER_KEY=0x... npx hardhat run scripts/deploy-public-token-factory.js --network tpix
 *
 * Env (all optional):
 *   FACTORY_OWNER      initial owner (default = deployer). Pass the TPIXOwnerTimelock address to start behind the
 *                      48 h timelock (Ownable2Step is used, so a later handover = transferOwnership + accept).
 *   FEE_RECIPIENT      where fees go (default = deployer)
 *   CREATION_FEE_TPIX  fee in whole TPIX (default 100; 0 = free; cap is MAX_FEE = 10,000)
 *   UPDATE_REGISTRY=1  after a REAL deploy, append the entry to deployed-contracts.json (verified:false)
 *
 * Nothing already deployed is touched: this is a brand-new contract, TPIXTokenFactoryV2 and its creators keep their bytecode.
 */
const hre = require("hardhat");
const fs = require("fs");
const path = require("path");

const REGISTRY_PATH = path.join(__dirname, "..", "deployed-contracts.json");
const EIP170 = 24576;

function addr(name, fallback) {
    const v = (process.env[name] || "").trim();
    if (!v) return fallback;
    if (!hre.ethers.isAddress(v)) throw new Error(`${name} is not an address: ${v}`);
    return hre.ethers.getAddress(v);
}

async function main() {
    const { ethers, network } = hre;
    const isDry = network.name === "hardhat" || network.name === "localhost";
    const [deployer] = await ethers.getSigners();
    if (!deployer) throw new Error("no signer — set DEPLOYER_KEY for --network tpix");

    const owner = addr("FACTORY_OWNER", deployer.address);
    const recipient = addr("FEE_RECIPIENT", deployer.address);
    const feeTpix = (process.env.CREATION_FEE_TPIX || "100").trim();
    if (!/^\d+(\.\d+)?$/.test(feeTpix)) throw new Error(`CREATION_FEE_TPIX must be a number: ${feeTpix}`);
    const fee = ethers.parseEther(feeTpix);

    const chainId = (await ethers.provider.getNetwork()).chainId;
    if (!isDry && chainId !== 4289n) throw new Error(`expected chainId 4289, got ${chainId}`);

    const F = await ethers.getContractFactory("TPIXPublicTokenFactory");
    const size = (F.bytecode.length - 2) / 2;
    if (size > EIP170) throw new Error(`init code ${size} B is above the EIP-170 limit`);

    console.log(`network   : ${network.name} (chainId ${chainId})`);
    console.log(`deployer  : ${deployer.address}`);
    console.log(`owner     : ${owner}`);
    console.log(`feeTo     : ${recipient}`);
    console.log(`fee       : ${feeTpix} TPIX`);

    const c = await F.deploy(owner, recipient, fee);
    await c.waitForDeployment();
    const address = await c.getAddress();
    console.log(`deployed  : ${address}`);

    if (isDry) {
        console.log("dry run — registry not touched");
        return;
    }

    // Sanity: what is on chain now is what we configured
    if ((await c.owner()) !== owner || (await c.feeRecipient()) !== recipient || (await c.creationFee()) !== fee) {
        throw new Error("on-chain state differs from the configured values — do not register this address");
    }

    if (process.env.UPDATE_REGISTRY === "1") {
        const registry = JSON.parse(fs.readFileSync(REGISTRY_PATH, "utf8"));
        registry.contracts = (registry.contracts || []).filter((x) => x.name !== "TPIXPublicTokenFactory");
        registry.contracts.push({
            name: "TPIXPublicTokenFactory",
            category: "token-factory",
            address,
            sourceFile: "contracts/src/token-factory/TPIXPublicTokenFactory.sol",
            description: "Self-service ERC-20 factory — anyone creates a token (PublicToken) by paying the TPIX fee",
            compilerVersion: "0.8.24",
            optimizer: { enabled: true, runs: 200 },
            evmVersion: "london",
            verified: false,
            deployedAt: new Date().toISOString().slice(0, 10),
        });
        registry.updated = new Date().toISOString().slice(0, 10);
        fs.writeFileSync(REGISTRY_PATH, JSON.stringify(registry, null, 2) + "\n");
        console.log("registry updated (verified:false) — run: npm run verify:sources");
    } else {
        console.log("registry NOT updated — add the entry yourself or re-run with UPDATE_REGISTRY=1 next time");
    }
}

main().catch((e) => {
    console.error(e.message || e);
    process.exit(1);
});
