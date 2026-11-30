const { expect } = require("chai");
const { ethers } = require("hardhat");
const { time } = require("@nomicfoundation/hardhat-network-helpers");
const fs = require("fs");
const os = require("os");
const path = require("path");

const handover = require("../scripts/lib/timelock-handover");

const DELAY = 172800n; // 48 h
const U = (n) => BigInt(n) * 10n ** 6n; // USDT_TPIX 6 decimals
const T = (n) => ethers.parseEther(String(n));

describe("Timelock handover (scripts/handover-to-timelock.js)", function () {
    let eoa, backup, guardian, relayer, attacker, other;
    let usdt, minter, vault, registry, kyc, factory;
    let recordDir, logs;

    async function deployAll() {
        [eoa, backup, guardian, relayer, attacker, other] = await ethers.getSigners();

        usdt = await (await ethers.getContractFactory("USDT_TPIX")).deploy();
        minter = await (await ethers.getContractFactory("TPIXBridgeMinter")).deploy(await usdt.getAddress(), U(1000), U(5000));
        vault = await (await ethers.getContractFactory("TPIXBridgeVault")).deploy(T(10), T(100000), T(100000), T(500000));
        registry = await (await ethers.getContractFactory("NodeRegistryV2")).deploy();
        kyc = await (await ethers.getContractFactory("ValidatorKYC")).deploy(ethers.id("consent v1"));
        factory = await (await ethers.getContractFactory("TPIXDEXFactory")).deploy(eoa.address);

        // live setup: minter is the USDT bridge, a server guardian already exists on both bridge contracts
        await usdt.setBridge(await minter.getAddress(), true);
        await minter.setRelayer(relayer.address, true);
        await minter.setGuardian(guardian.address, true);
        await vault.setRelayer(relayer.address, true);
        await vault.setGuardian(guardian.address, true);
    }

    async function makeCtx(mode, overrides = {}) {
        const targets = [
            { name: "USDT_TPIX", address: await usdt.getAddress(), guardians: false },
            { name: "TPIXBridgeMinter", address: await minter.getAddress(), guardians: true },
            { name: "TPIXBridgeVault", address: await vault.getAddress(), guardians: true },
            { name: "NodeRegistryV2", address: await registry.getAddress(), guardians: false },
            { name: "ValidatorKYC", address: await kyc.getAddress(), guardians: false },
            { name: "TPIXDEXFactory", address: await factory.getAddress(), guardians: false, kind: "feeToSetter" },
        ];
        const config = {
            mode,
            expectedChainId: 4289,
            minDelay: DELAY,
            ownerEoa: eoa.address,
            backupCanceller: backup.address,
            timelock: null,
            guardians: [eoa.address],
            includeFactories: false,
            targets,
            others: [],
            recordPath: path.join(recordDir, "timelock-4289.json"),
            ...overrides,
        };
        return { ethers, signer: overrides.signer || eoa, config, log: (...a) => logs.push(a.join(" ")) };
    }

    async function runModes(...modes) {
        const out = {};
        for (const m of modes) out[m] = await handover.run(await makeCtx(m));
        return out;
    }

    async function timelock() {
        const rec = JSON.parse(fs.readFileSync(path.join(recordDir, "timelock-4289.json"), "utf8"));
        return ethers.getContractAt("TPIXOwnerTimelock", rec.address);
    }

    /** schedule an owner call now (with the real delay) — returns args for execute/cancel */
    async function schedule(tl, target, data, label) {
        const args = [await target.getAddress(), 0, data, ethers.ZeroHash, ethers.id(label)];
        await tl.connect(eoa).schedule(...args, DELAY);
        return args;
    }

    beforeEach(async function () {
        recordDir = fs.mkdtempSync(path.join(os.tmpdir(), "tpix-timelock-"));
        logs = [];
        await deployAll();
    });

    afterEach(function () {
        fs.rmSync(recordDir, { recursive: true, force: true });
    });

    it("chain is 4289 locally too (hardhat.config) and the wrong chain id is refused", async function () {
        expect((await ethers.provider.getNetwork()).chainId).to.equal(4289n);
        const ctx = await makeCtx("plan", { expectedChainId: 1 });
        await expect(handover.run(ctx)).to.be.rejectedWith(/wrong chain/);
    });

    it("configFromEnv reads the real registry: default plan, 48 h, EOA from NodeRegistryV2, factories off", async function () {
        const registryPath = path.join(__dirname, "..", "deployed-contracts.json");
        const cfg = handover.configFromEnv({ ethers, env: {}, registryPath, recordDir });
        expect(cfg.mode).to.equal("plan");
        expect(cfg.minDelay).to.equal(DELAY);
        expect(cfg.ownerEoa).to.equal("0xD2eAB07809921fcB36c7AB72D7B5D8D2C12A67d7");
        expect(cfg.targets.map((t) => t.name)).to.deep.equal([
            "USDT_TPIX", "TPIXBridgeMinter", "TPIXBridgeVault", "NodeRegistryV2", "ValidatorKYC", "TPIXDEXFactory",
        ]);
        expect(cfg.targets.find((t) => t.name === "NodeRegistryV2").address).to.equal("0x0611E3747B3D29d5f2a6347a66e93dE066344098");
        expect(cfg.targets.find((t) => t.name === "ValidatorKYC").address).to.equal("0x55E918D8D4D3EC9499f26981B49769Af7Fc094a3");

        const withF = handover.configFromEnv({ ethers, env: { INCLUDE_FACTORIES: "1", BACKUP_CANCELLER: backup.address, HANDOVER_MODE: "deploy" }, registryPath, recordDir });
        expect(withF.targets.map((t) => t.name)).to.include.members(["TPIXTokenFactoryV2", "TPIXNFTFactory"]);

        expect(() => handover.configFromEnv({ ethers, env: { HANDOVER_MODE: "deploy" }, registryPath, recordDir })).to.throw(/BACKUP_CANCELLER/);
        expect(() => handover.configFromEnv({ ethers, env: { HANDOVER_MODE: "nuke" }, registryPath, recordDir })).to.throw(/HANDOVER_MODE/);
    });

    it("plan sends nothing and reports current owners", async function () {
        const before = await ethers.provider.getBlockNumber();
        const status = await handover.run(await makeCtx("plan"));
        expect(await ethers.provider.getBlockNumber()).to.equal(before);
        expect(status.timelock).to.equal(null);
        expect(status.targets.find((t) => t.name === "ValidatorKYC").kind).to.equal("ownable"); // one-step Ownable
        expect(status.targets.find((t) => t.name === "NodeRegistryV2").kind).to.equal("ownable2step");
        for (const t of status.targets) expect(t.controller).to.equal(eoa.address);
    });

    describe("after deploy → transfer → accept → finalize", function () {
        let tl;
        beforeEach(async function () {
            const out = await runModes("deploy", "transfer", "accept", "finalize");
            expect(out.finalize, logs.join("\n")).to.deep.equal([]); // verify() found no problems
            tl = await timelock();
        });

        it("every contract is owned by the timelock, nothing pending, delay is 48 h", async function () {
            const addr = await tl.getAddress();
            expect(await tl.getMinDelay()).to.equal(DELAY);
            for (const c of [usdt, minter, vault, registry]) {
                expect(await c.owner()).to.equal(addr);
                expect(await c.pendingOwner()).to.equal(ethers.ZeroAddress);
            }
            expect(await kyc.owner()).to.equal(addr);
            expect(await factory.feeToSetter()).to.equal(addr);

            // roles: EOA proposes + executes, backup only cancels, no external admin, executor not open
            const [ADMIN, PROPOSER, EXECUTOR, CANCELLER] = await Promise.all([
                tl.DEFAULT_ADMIN_ROLE(), tl.PROPOSER_ROLE(), tl.EXECUTOR_ROLE(), tl.CANCELLER_ROLE(),
            ]);
            expect(await tl.hasRole(ADMIN, addr)).to.equal(true);
            expect(await tl.hasRole(ADMIN, eoa.address)).to.equal(false);
            expect(await tl.hasRole(PROPOSER, eoa.address)).to.equal(true);
            expect(await tl.hasRole(EXECUTOR, eoa.address)).to.equal(true);
            expect(await tl.hasRole(EXECUTOR, ethers.ZeroAddress)).to.equal(false);
            expect(await tl.hasRole(CANCELLER, backup.address)).to.equal(true);
            expect(await tl.hasRole(PROPOSER, backup.address)).to.equal(false);
            expect(await tl.hasRole(EXECUTOR, backup.address)).to.equal(false);

            // the record holds the address only
            const rec = JSON.parse(fs.readFileSync(path.join(recordDir, "timelock-4289.json"), "utf8"));
            expect(rec.address).to.equal(addr);
            expect(JSON.stringify(rec)).to.not.match(/privateKey|mnemonic|DEPLOYER_KEY/i);
        });

        it("the EOA can no longer call owner functions directly", async function () {
            await expect(minter.setRelayer(attacker.address, true)).to.be.revertedWithCustomError(minter, "OwnableUnauthorizedAccount");
            await expect(vault.setDailyCap(T(1))).to.be.revertedWithCustomError(vault, "OwnableUnauthorizedAccount");
            await expect(usdt.setBridge(attacker.address, true)).to.be.revertedWithCustomError(usdt, "OwnableUnauthorizedAccount");
            await expect(registry.setRegistrationPaused(false)).to.be.revertedWithCustomError(registry, "OwnableUnauthorizedAccount");
            await expect(kyc.updateConsentText(ethers.id("x"))).to.be.revertedWithCustomError(kyc, "OwnableUnauthorizedAccount");
            await expect(factory.setFeeTo(eoa.address)).to.be.revertedWith("TPIX: FORBIDDEN");
            await expect(minter.unpause()).to.be.revertedWithCustomError(minter, "OwnableUnauthorizedAccount");
        });

        it("an owner action scheduled now cannot run before 48 h, runs after", async function () {
            const data = minter.interface.encodeFunctionData("setDailyCap", [U(9000)]);
            const args = await schedule(tl, minter, data, "raise-cap");

            await expect(tl.connect(eoa).execute(...args)).to.be.revertedWithCustomError(tl, "TimelockUnexpectedOperationState");
            await time.increase(Number(DELAY) - 60);
            await expect(tl.connect(eoa).execute(...args)).to.be.revertedWithCustomError(tl, "TimelockUnexpectedOperationState");

            await time.increase(60);
            await expect(tl.connect(attacker).execute(...args)).to.be.revertedWithCustomError(tl, "AccessControlUnauthorizedAccount");
            await tl.connect(eoa).execute(...args);
            expect(await minter.dailyCap()).to.equal(U(9000));
        });

        it("a shorter delay is refused and only the EOA may schedule", async function () {
            const data = vault.interface.encodeFunctionData("setDailyCap", [T(1)]);
            const args = [await vault.getAddress(), 0, data, ethers.ZeroHash, ethers.id("short")];
            await expect(tl.connect(eoa).schedule(...args, DELAY - 1n)).to.be.revertedWithCustomError(tl, "TimelockInsufficientDelay");
            await expect(tl.connect(backup).schedule(...args, DELAY)).to.be.revertedWithCustomError(tl, "AccessControlUnauthorizedAccount");
            await expect(tl.connect(attacker).schedule(...args, DELAY)).to.be.revertedWithCustomError(tl, "AccessControlUnauthorizedAccount");
        });

        it("the backup wallet can cancel; a stranger cannot", async function () {
            const data = usdt.interface.encodeFunctionData("setBridge", [attacker.address, true]);
            const args = await schedule(tl, usdt, data, "suspicious");
            const id = await tl.hashOperation(...args);

            await expect(tl.connect(attacker).cancel(id)).to.be.revertedWithCustomError(tl, "AccessControlUnauthorizedAccount");
            await tl.connect(backup).cancel(id);
            expect(await tl.isOperation(id)).to.equal(false);

            await time.increase(Number(DELAY) + 1);
            await expect(tl.connect(eoa).execute(...args)).to.be.revertedWithCustomError(tl, "TimelockUnexpectedOperationState");
            expect(await usdt.bridges(attacker.address)).to.equal(false);
        });

        it("guardian pause on the bridge contracts is still instant (server guardian and the EOA)", async function () {
            await minter.connect(guardian).pause();
            expect(await minter.paused()).to.equal(true);
            await expect(minter.connect(relayer).mint(other.address, U(1), ethers.id("d1"))).to.be.revertedWithCustomError(minter, "EnforcedPause");

            // transfer made the EOA a guardian, so it keeps its own instant pause after losing ownership
            expect(await vault.guardians(eoa.address)).to.equal(true);
            await vault.connect(eoa).pause();
            expect(await vault.paused()).to.equal(true);

            await expect(minter.connect(attacker).pause()).to.be.revertedWithCustomError(minter, "NotGuardian");

            // unpause is owner-only → goes through the 48 h delay
            const data = minter.interface.encodeFunctionData("unpause");
            const args = await schedule(tl, minter, data, "unpause-minter");
            await time.increase(Number(DELAY));
            await tl.connect(eoa).execute(...args);
            expect(await minter.paused()).to.equal(false);
        });

        it("re-running every mode is a no-op (no transaction)", async function () {
            const before = await ethers.provider.getBlockNumber();
            const out = await runModes("plan", "deploy", "transfer", "accept", "finalize", "verify");
            expect(await ethers.provider.getBlockNumber()).to.equal(before);
            expect(out.finalize).to.deep.equal([]);
            expect(out.verify).to.deep.equal([]);
            expect(Object.values(out.transfer).every((v) => v === "skip")).to.equal(true);
        });
    });

    it("each step is idempotent on its own, and finalize refuses while anything is half-way", async function () {
        await runModes("deploy");
        const tl = await timelock();
        const addr = await tl.getAddress();
        expect(await tl.getMinDelay()).to.equal(0n);

        // deploy again reuses the record
        await runModes("deploy");
        expect(await (await timelock()).getAddress()).to.equal(addr);

        await runModes("transfer");
        expect(await minter.pendingOwner()).to.equal(addr);
        expect(await kyc.owner()).to.equal(addr); // one-step Ownable: done at once
        expect(await factory.feeToSetter()).to.equal(addr);

        await expect(handover.run(await makeCtx("finalize"))).to.be.rejectedWith(/not finalizing.*USDT_TPIX/);
        expect(await tl.getMinDelay()).to.equal(0n);

        const before = await ethers.provider.getBlockNumber();
        await runModes("transfer");
        expect(await ethers.provider.getBlockNumber()).to.equal(before);

        await runModes("accept", "accept");
        expect(await minter.owner()).to.equal(addr);
        expect(await handover.run(await makeCtx("finalize"))).to.deep.equal([]);
        expect(await tl.getMinDelay()).to.equal(DELAY);
    });

    it("a target owned by another key is skipped by transfer and blocks finalize (factory flag case)", async function () {
        const foreign = await (await ethers.getContractFactory("ValidatorKYC")).connect(other).deploy(ethers.id("c"));
        await runModes("deploy");
        const ctx = await makeCtx("transfer");
        ctx.config.targets.push({ name: "TPIXTokenFactoryV2", address: await foreign.getAddress(), guardians: false });
        const res = await handover.run(ctx);
        expect(res.TPIXTokenFactoryV2).to.equal("not-signer");
        expect(await foreign.owner()).to.equal(other.address);

        await runModes("accept");
        const fin = await makeCtx("finalize");
        fin.config.targets = ctx.config.targets;
        await expect(handover.run(fin)).to.be.rejectedWith(/TPIXTokenFactoryV2/);

        // that key runs transfer itself (INCLUDE_FACTORIES=1 + its own DEPLOYER_KEY)
        const own = await makeCtx("transfer", { signer: other });
        own.config.targets = ctx.config.targets;
        expect((await handover.run(own)).TPIXTokenFactoryV2).to.equal("sent");
        expect(await handover.run(fin)).to.deep.equal([]);
    });

    it("deploy refuses a signer that is not the owner EOA and a backup equal to the EOA", async function () {
        await expect(handover.run(await makeCtx("deploy", { signer: attacker }))).to.be.rejectedWith(/must be signed by/);
        await expect(handover.run(await makeCtx("deploy", { backupCanceller: eoa.address }))).to.be.rejectedWith(/different wallet/);
    });
});
