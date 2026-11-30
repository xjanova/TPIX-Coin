/**
 * RewardToken แบบ dividend — ได้ปันผลเฉพาะช่วงที่ถือจริง
 *
 * บั๊กเดิม: dividendCorrection ไม่เคยถูกเขียน ส่วนแบ่งคิดจาก "ยอดที่ถือตอนนี้ × dividendPerShare ทั้งประวัติ"
 * คนซื้อทีหลังเคลมย้อนหลังได้ และย้ายเหรียญไปกระเป๋าใหม่แล้วเคลมซ้ำจนกองหมด (เชน gas ฟรี)
 */
const { expect } = require("chai");
const { ethers } = require("hardhat");

const E18 = 10n ** 18n;
const SUPPLY = 1_000_000n * E18;

describe("RewardToken — dividend accounting", function () {
    let issuer, alice, bob, carol, dave, eve;

    beforeEach(async function () {
        [, issuer, alice, bob, carol, dave, eve] = await ethers.getSigners();
    });

    /** issuer = เจ้าของ (ยกเว้นค่าธรรมเนียม) แจกให้ alice แล้ว alice โอนจ่ายค่าธรรมเนียม 10% */
    async function deploy(rewardType = 1) {
        const F = await ethers.getContractFactory("RewardToken");
        const t = await F.deploy(
            "Reward", "RWD", 18, SUPPLY, issuer.address,
            true, true, true, true,
            rewardType, 1000, 0, 0, 0
        );
        await t.waitForDeployment();
        await t.connect(issuer).transfer(alice.address, 10_000n * E18);
        return t;
    }

    async function owedTotal(t, wallets) {
        let s = 0n;
        for (const w of wallets) {
            s += await t.withdrawableDividendOf(w.address);
            s += await t.withdrawnDividends(w.address);
        }
        return s;
    }

    it("ผู้ถือตอนแจกได้ส่วนแบ่งตามสัดส่วน รวมแล้วไม่เกินกอง และเคลมได้จริง", async function () {
        const t = await deploy();
        await t.connect(alice).transfer(bob.address, 1_000n * E18); // fee 100 เข้ากอง
        const pool = await t.balanceOf(await t.getAddress());
        expect(pool).to.equal(100n * E18);

        const sum = await owedTotal(t, [issuer, alice, bob]);
        expect(sum).to.be.lte(pool);
        expect(pool - sum).to.be.lt(10n);

        // สัดส่วน: issuer ถือ 990,000 จาก 999,900 ที่มีสิทธิ์ (bob ได้ 900 หลังแจก alice ถือ 9,000)
        const due = await t.withdrawableDividendOf(issuer.address);
        const before = await t.balanceOf(issuer.address);
        await t.connect(issuer).claimDividend();
        expect(await t.balanceOf(issuer.address)).to.equal(before + due);
        expect(await t.withdrawableDividendOf(issuer.address)).to.equal(0n);
    });

    it("คนที่ได้เหรียญหลังการแจก เคลมปันผลย้อนหลังไม่ได้", async function () {
        const t = await deploy();
        await t.connect(alice).transfer(bob.address, 1_000n * E18);
        await t.connect(issuer).transfer(carol.address, 50_000n * E18);
        expect(await t.withdrawableDividendOf(carol.address)).to.equal(0n);
        await expect(t.connect(carol).claimDividend()).to.be.revertedWith("RT: no dividends");
    });

    it("เคลมแล้วย้ายเหรียญต่อเป็นทอด ๆ เคลมซ้ำไม่ได้ และยอดรวมไม่เกินกอง", async function () {
        const t = await deploy();
        await t.connect(alice).transfer(bob.address, 1_000n * E18);
        const pool = await t.balanceOf(await t.getAddress());

        await t.connect(alice).claimDividend();
        // ยกเว้นค่าธรรมเนียมให้สายที่ย้าย เพื่อไม่ให้การย้ายสร้างปันผลก้อนใหม่ปนผล
        for (const w of [alice, dave, eve]) await t.connect(issuer).setExcludedFromFee(w.address, true);
        await t.connect(alice).transfer(dave.address, await t.balanceOf(alice.address));
        await t.connect(dave).transfer(eve.address, await t.balanceOf(dave.address));

        for (const w of [alice, dave, eve]) {
            expect(await t.withdrawableDividendOf(w.address)).to.equal(0n);
        }
        expect(await owedTotal(t, [issuer, alice, bob, dave, eve])).to.be.lte(pool);
    });

    it("ขายหมดแล้วยังเคลมปันผลช่วงที่เคยถือได้", async function () {
        const t = await deploy();
        await t.connect(alice).transfer(bob.address, 1_000n * E18);
        const due = await t.withdrawableDividendOf(alice.address);
        expect(due).to.be.greaterThan(0n);

        await t.connect(issuer).setExcludedFromFee(alice.address, true);
        await t.connect(alice).transfer(dave.address, await t.balanceOf(alice.address));
        expect(await t.balanceOf(alice.address)).to.equal(0n);
        expect(await t.withdrawableDividendOf(alice.address)).to.equal(due);

        await t.connect(alice).claimDividend();
        expect(await t.balanceOf(alice.address)).to.equal(due);
    });

    it("การแจกหลายรอบ: ทุกคนได้ตามช่วงที่ถือ และกองพอจ่ายทุกคน", async function () {
        const t = await deploy();
        for (let i = 0; i < 5; i++) {
            await t.connect(alice).transfer(bob.address, 100n * E18);
            await t.connect(bob).transfer(carol.address, 50n * E18);
            await t.connect(carol).transfer(alice.address, 10n * E18);
        }
        const wallets = [issuer, alice, bob, carol];
        const pool = await t.getAddress();
        const fees = await t.balanceOf(pool);
        let claimed = 0n;
        for (const w of wallets) {
            const due = await t.withdrawableDividendOf(w.address);
            if (due > 0n) { await t.connect(w).claimDividend(); claimed += due; }
        }
        // ทุกการเคลมสำเร็จ ยอดที่จ่ายรวมไม่เกินค่าธรรมเนียมที่เก็บ และเหลือเศษปัดแค่ไม่กี่ wei
        expect(claimed).to.be.lte(fees);
        expect(fees - claimed).to.be.lt(100n);
        expect(await t.balanceOf(pool)).to.equal(fees - claimed);
        for (const w of wallets) expect(await t.withdrawableDividendOf(w.address)).to.equal(0n);
    });

    it("mint และ burn หลังการแจก ไม่สร้างหรือทำลายสิทธิ์ปันผลย้อนหลัง", async function () {
        const t = await deploy();
        await t.connect(alice).transfer(bob.address, 1_000n * E18);
        const issuerDue = await t.withdrawableDividendOf(issuer.address);

        await t.connect(issuer).mint(carol.address, 100_000n * E18);
        expect(await t.withdrawableDividendOf(carol.address)).to.equal(0n);

        await t.connect(issuer).burn(500_000n * E18);
        expect(await t.withdrawableDividendOf(issuer.address)).to.equal(issuerDue);
    });

    it("ห้ามโอนเหรียญเข้ากองปันผลตรง ๆ และห้าม blacklist กองปันผล", async function () {
        const t = await deploy();
        const pool = await t.getAddress();
        await expect(t.connect(alice).transfer(pool, E18)).to.be.revertedWith("RT: send to pool");
        await expect(t.connect(issuer).setBlacklist(pool, true)).to.be.revertedWith("RT: cannot blacklist pool");
    });

    it("minHoldForReward: ยอดต่ำกว่าเกณฑ์เคลมไม่ได้ แต่สิทธิ์ไม่หาย", async function () {
        const F = await ethers.getContractFactory("RewardToken");
        const t = await F.deploy("Reward", "RWD", 18, SUPPLY, issuer.address,
            true, true, true, true, 1, 1000, 5_000n * E18, 0, 0);
        await t.connect(issuer).transfer(alice.address, 10_000n * E18);
        await t.connect(alice).transfer(bob.address, 6_000n * E18); // alice เหลือ 4,000 < 5,000
        const due = await t.withdrawableDividendOf(alice.address);
        expect(due).to.be.greaterThan(0n);
        await expect(t.connect(alice).claimDividend()).to.be.revertedWith("RT: below min hold");
        expect(await t.withdrawableDividendOf(alice.address)).to.equal(due);
    });

    it("ซัพพลายเกิน MAX_SUPPLY สร้างหรือ mint ไม่ได้ (เฉพาะโหมดปันผล)", async function () {
        const F = await ethers.getContractFactory("RewardToken");
        const max = 10n ** 33n;
        await expect(F.deploy("R", "R", 18, max + 1n, issuer.address, true, true, true, true, 1, 100, 0, 0, 0))
            .to.be.revertedWith("RT: supply too large");
        const t = await F.deploy("R", "R", 18, max, issuer.address, true, true, true, true, 1, 100, 0, 0, 0);
        await expect(t.connect(issuer).mint(alice.address, 1n)).to.be.revertedWith("RT: supply too large");

        // reflection ไม่มีบัญชีปันผล — ซัพพลายใหญ่กว่าเพดานได้ และโอน/เผาค่าธรรมเนียมได้ปกติ
        const r = await F.deploy("R", "R", 18, max * 10n, issuer.address, true, true, true, true, 0, 100, 0, 0, 0);
        await r.connect(issuer).mint(alice.address, max);
        await r.connect(alice).transfer(bob.address, max);
        expect(await r.balanceOf(bob.address)).to.equal(max - max / 100n);
    });

    it("ไม่มีผู้มีสิทธิ์ตอนเก็บค่าธรรมเนียม — ทบไปแจกรอบหน้า ไม่ค้างถาวร", async function () {
        const F = await ethers.getContractFactory("RewardToken");
        // issuer ยกเว้นค่าธรรมเนียม ถือเกือบทั้งหมด; ทดสอบผ่าน undistributedDividends โดยตรง
        const t = await F.deploy("R", "R", 18, SUPPLY, issuer.address, true, true, true, true, 1, 1000, 0, 0, 0);
        await t.connect(issuer).transfer(alice.address, 1_000n * E18);
        await t.connect(alice).transfer(bob.address, 1_000n * E18);
        expect(await t.undistributedDividends()).to.equal(0n);
        expect(await t.totalDividends()).to.equal(100n * E18);
    });

    it("reflection (type 0) ไม่แตะบัญชีปันผล", async function () {
        const t = await deploy(0);
        await t.connect(alice).transfer(bob.address, 1_000n * E18);
        expect(await t.dividendPerShare()).to.equal(0n);
        expect(await t.totalSupply()).to.equal(SUPPLY - 100n * E18);
    });
});
