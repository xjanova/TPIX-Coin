/**
 * TPIXPublicTokenFactory — ผู้ใช้สร้างเหรียญ ERC-20 เองโดยจ่ายค่าธรรมเนียมเป็น TPIX native
 * (ต่างจาก TPIXTokenFactoryV2 ที่ create* เป็น onlyOwner)
 */
const { expect } = require("chai");
const { ethers } = require("hardhat");

const E18 = 10n ** 18n;
const FEE = 5n * E18;
const SUPPLY = 1_000_000n * E18;

describe("TPIXPublicTokenFactory", function () {
    let owner, treasury, alice, bob, factory;

    beforeEach(async function () {
        [owner, treasury, alice, bob] = await ethers.getSigners();
        const F = await ethers.getContractFactory("TPIXPublicTokenFactory");
        factory = await F.deploy(owner.address, treasury.address, FEE);
        await factory.waitForDeployment();
    });

    async function create(signer, sym = "ABC", opts = {}) {
        const o = { name: "Alpha Coin", dec: 18, supply: SUPPLY, mint: false, burn: false, value: FEE, ...opts };
        return factory.connect(signer).createToken(o.name, sym, o.dec, o.supply, o.mint, o.burn, { value: o.value });
    }
    async function tokenFrom(tx) {
        const r = await tx.wait();
        const ev = r.logs.map((l) => { try { return factory.interface.parseLog(l); } catch { return null; } })
            .find((l) => l && l.name === "TokenCreated");
        return ethers.getContractAt("PublicToken", ev.args.token);
    }

    describe("create", function () {
        it("ใครก็สร้างเองได้: ผู้สร้างเป็น owner และได้ supply ทั้งหมด", async function () {
            const tx = await create(alice);
            await expect(tx).to.emit(factory, "TokenCreated");
            const t = await tokenFrom(tx);
            expect(await t.owner()).to.equal(alice.address);
            expect(await t.balanceOf(alice.address)).to.equal(SUPPLY);
            expect(await t.name()).to.equal("Alpha Coin");
            expect(await t.symbol()).to.equal("ABC");
            expect(await t.decimals()).to.equal(18);
            expect(await factory.totalTokens()).to.equal(1);
            expect(await factory.tokensOf(alice.address)).to.deep.equal([await t.getAddress()]);
            expect((await factory.tokenRecords(await t.getAddress())).creator).to.equal(alice.address);
        });

        it("โอนค่าธรรมเนียมให้ feeRecipient ทันที และไม่มี TPIX ค้างในสัญญา", async function () {
            const before = await ethers.provider.getBalance(treasury.address);
            await create(alice);
            expect(await ethers.provider.getBalance(treasury.address)).to.equal(before + FEE);
            expect(await ethers.provider.getBalance(await factory.getAddress())).to.equal(0n);
        });

        it("decimals กำหนดเองได้", async function () {
            const t = await tokenFrom(await create(alice, "SIX", { dec: 6 }));
            expect(await t.decimals()).to.equal(6);
        });

        it("ค่าธรรมเนียมผิด (น้อย/มาก/ศูนย์) ถูกปฏิเสธ", async function () {
            await expect(create(alice, "ABC", { value: FEE - 1n })).to.be.revertedWithCustomError(factory, "WrongFee");
            await expect(create(alice, "ABC", { value: FEE + 1n })).to.be.revertedWithCustomError(factory, "WrongFee");
            await expect(create(alice, "ABC", { value: 0n })).to.be.revertedWithCustomError(factory, "WrongFee");
        });

        it("ค่าธรรมเนียม 0: ต้องไม่ส่งเงินมา", async function () {
            await factory.setCreationFee(0);
            await expect(create(alice, "FREE", { value: 0n })).to.emit(factory, "TokenCreated");
            await expect(create(alice, "FREE2", { value: 1n })).to.be.revertedWithCustomError(factory, "WrongFee");
        });

        it("พารามิเตอร์ผิดถูกปฏิเสธ", async function () {
            await expect(create(alice, "", {})).to.be.revertedWithCustomError(factory, "InvalidSymbol");
            await expect(create(alice, "TOOLONGSYMBOL1")).to.be.revertedWithCustomError(factory, "InvalidSymbol");
            await expect(create(alice, "A B")).to.be.revertedWithCustomError(factory, "InvalidSymbol");
            await expect(create(alice, "ไทย")).to.be.revertedWithCustomError(factory, "InvalidSymbol");
            await expect(create(alice, "OK", { name: "" })).to.be.revertedWithCustomError(factory, "InvalidName");
            await expect(create(alice, "OK", { name: " lead" })).to.be.revertedWithCustomError(factory, "InvalidName");
            await expect(create(alice, "OK", { name: "a".repeat(65) })).to.be.revertedWithCustomError(factory, "InvalidName");
            await expect(create(alice, "OK", { name: "bad\nname" })).to.be.revertedWithCustomError(factory, "InvalidName");
            await expect(create(alice, "OK", { dec: 19 })).to.be.revertedWithCustomError(factory, "InvalidDecimals");
            await expect(create(alice, "OK", { supply: 0n })).to.be.revertedWithCustomError(factory, "InvalidSupply");
            await expect(create(alice, "OK", { supply: 2n ** 128n })).to.be.revertedWithCustomError(factory, "InvalidSupply");
        });

        it("กันซ้ำ: symbol เดียวกันสร้างซ้ำไม่ได้ (ไม่สนตัวพิมพ์) แม้คนละกระเป๋า", async function () {
            await create(alice, "Moon");
            await expect(create(bob, "MOON")).to.be.revertedWithCustomError(factory, "SymbolAlreadyUsed");
            await expect(create(alice, "moon")).to.be.revertedWithCustomError(factory, "SymbolAlreadyUsed");
            expect(await factory.isSymbolAvailable("moon")).to.equal(false);
            expect(await factory.isSymbolAvailable("Sun")).to.equal(true);
        });

        it("symbol ที่สงวนไว้ (TPIX/WTPIX/USDT) สร้างไม่ได้ และ owner จองเพิ่ม/ปลดได้", async function () {
            await expect(create(alice, "tpix")).to.be.revertedWithCustomError(factory, "SymbolAlreadyUsed");
            await expect(create(alice, "USDT")).to.be.revertedWithCustomError(factory, "SymbolAlreadyUsed");
            await factory.reserveSymbol("BTC");
            await expect(create(alice, "BTC")).to.be.revertedWithCustomError(factory, "SymbolAlreadyUsed");
            await factory.releaseSymbol("BTC");
            await expect(create(alice, "BTC")).to.emit(factory, "TokenCreated");
        });

        it("symbol ที่มีเหรียญใช้แล้วปลดไม่ได้ และจองทับไม่ได้", async function () {
            await create(alice, "USED");
            await expect(factory.releaseSymbol("USED")).to.be.revertedWithCustomError(factory, "SymbolNotReserved");
            await expect(factory.reserveSymbol("USED")).to.be.revertedWithCustomError(factory, "SymbolAlreadyUsed");
        });

        it("ถ้า feeRecipient รับเงินไม่ได้ ทั้งธุรกรรม revert (ไม่เหลือเหรียญกำพร้า)", async function () {
            const R = await ethers.getContractFactory("RevertingReceiver");
            const bad = await R.deploy();
            await factory.setFeeRecipient(await bad.getAddress());
            await expect(create(alice)).to.be.revertedWithCustomError(factory, "FeeTransferFailed");
            expect(await factory.totalTokens()).to.equal(0);
            expect(await factory.isSymbolAvailable("ABC")).to.equal(true);
        });
    });

    describe("ตัวเหรียญ mintable / burnable", function () {
        it("mintable=true: เฉพาะเจ้าของ mint ได้", async function () {
            const t = await tokenFrom(await create(alice, "MNT", { mint: true }));
            await t.connect(alice).mint(bob.address, 5n);
            expect(await t.balanceOf(bob.address)).to.equal(5n);
            await expect(t.connect(bob).mint(bob.address, 1n)).to.be.revertedWithCustomError(t, "OwnableUnauthorizedAccount");
        });
        it("mintable=false: mint ไม่ได้แม้เป็นเจ้าของ", async function () {
            const t = await tokenFrom(await create(alice, "FIX"));
            await expect(t.connect(alice).mint(alice.address, 1n)).to.be.revertedWithCustomError(t, "NotMintable");
        });
        it("burnable=true: burn / burnFrom ทำงาน และ burnFrom ใช้ allowance", async function () {
            const t = await tokenFrom(await create(alice, "BRN", { burn: true }));
            await t.connect(alice).burn(10n);
            expect(await t.totalSupply()).to.equal(SUPPLY - 10n);
            await expect(t.connect(bob).burnFrom(alice.address, 1n)).to.be.reverted;
            await t.connect(alice).approve(bob.address, 3n);
            await t.connect(bob).burnFrom(alice.address, 3n);
            expect(await t.totalSupply()).to.equal(SUPPLY - 13n);
        });
        it("burnable=false: burn ไม่ได้", async function () {
            const t = await tokenFrom(await create(alice, "NOB"));
            await expect(t.connect(alice).burn(1n)).to.be.revertedWithCustomError(t, "NotBurnable");
            await expect(t.connect(alice).burnFrom(alice.address, 1n)).to.be.revertedWithCustomError(t, "NotBurnable");
        });
    });

    describe("admin", function () {
        it("เฉพาะ owner ตั้งค่าได้", async function () {
            await expect(factory.connect(alice).setCreationFee(1)).to.be.revertedWithCustomError(factory, "OwnableUnauthorizedAccount");
            await expect(factory.connect(alice).setFeeRecipient(alice.address)).to.be.revertedWithCustomError(factory, "OwnableUnauthorizedAccount");
            await expect(factory.connect(alice).pause()).to.be.revertedWithCustomError(factory, "OwnableUnauthorizedAccount");
            await expect(factory.connect(alice).reserveSymbol("X")).to.be.revertedWithCustomError(factory, "OwnableUnauthorizedAccount");
        });
        it("ค่าธรรมเนียมเกินเพดาน / recipient เป็นศูนย์ ถูกปฏิเสธ (รวมใน constructor)", async function () {
            await expect(factory.setCreationFee((await factory.MAX_FEE()) + 1n)).to.be.revertedWithCustomError(factory, "FeeAboveMax");
            await expect(factory.setFeeRecipient(ethers.ZeroAddress)).to.be.revertedWithCustomError(factory, "ZeroAddress");
            const F = await ethers.getContractFactory("TPIXPublicTokenFactory");
            await expect(F.deploy(owner.address, ethers.ZeroAddress, 0)).to.be.revertedWithCustomError(F, "ZeroAddress");
            await expect(F.deploy(owner.address, treasury.address, (await factory.MAX_FEE()) + 1n)).to.be.revertedWithCustomError(F, "FeeAboveMax");
        });
        it("เปลี่ยนค่าธรรมเนียมแล้วมีผลทันที และมี event", async function () {
            await expect(factory.setCreationFee(1n)).to.emit(factory, "CreationFeeChanged").withArgs(FEE, 1n);
            await expect(create(alice, "NEW", { value: 1n })).to.emit(factory, "TokenCreated");
        });
        it("pause: สร้างใหม่ไม่ได้, unpause แล้วสร้างได้, เหรียญเดิมไม่กระทบ", async function () {
            const t = await tokenFrom(await create(alice, "OLD"));
            await factory.pause();
            await expect(create(alice, "NEW")).to.be.revertedWithCustomError(factory, "EnforcedPause");
            await t.connect(alice).transfer(bob.address, 1n);
            await factory.unpause();
            await expect(create(alice, "NEW")).to.emit(factory, "TokenCreated");
        });
        it("ownership: 2 ขั้น (ต้อง accept) และ renounce ไม่ได้", async function () {
            await expect(factory.renounceOwnership()).to.be.revertedWithCustomError(factory, "RenounceDisabled");
            await factory.transferOwnership(bob.address);
            expect(await factory.owner()).to.equal(owner.address);
            await factory.connect(bob).acceptOwnership();
            expect(await factory.owner()).to.equal(bob.address);
        });
        it("getTokens แบ่งหน้าได้", async function () {
            await create(alice, "P1"); await create(alice, "P2"); await create(bob, "P3");
            expect((await factory.getTokens(0, 2)).length).to.equal(2);
            expect((await factory.getTokens(2, 10)).length).to.equal(1);
            expect((await factory.getTokens(5, 10)).length).to.equal(0);
            expect(await factory.tokensOfCount(alice.address)).to.equal(2);
        });
    });
});
