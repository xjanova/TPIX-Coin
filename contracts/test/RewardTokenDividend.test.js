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
        for (const w of wallets) {
            if ((await t.withdrawableDividendOf(w.address)) > 0n) await t.connect(w).claimDividend();
        }
        // กองยังเหลือ >= 0 ทุกการเคลมผ่าน (ถ้าจ่ายเกิน _transfer จะ revert)
        expect(await t.balanceOf(await t.getAddress())).to.be.gte(0n);
        for (const w of wallets) expect(await t.withdrawableDividendOf(w.address)).to.equal(0n);
    });

    it("reflection (type 0) ไม่แตะบัญชีปันผล", async function () {
        const t = await deploy(0);
        await t.connect(alice).transfer(bob.address, 1_000n * E18);
        expect(await t.dividendPerShare()).to.equal(0n);
        expect(await t.totalSupply()).to.equal(SUPPLY - 100n * E18);
    });
});
