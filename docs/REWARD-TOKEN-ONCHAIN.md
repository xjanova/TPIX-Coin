# RewardToken dividend fix — ยังไม่มีผลบนเชน / not live on chain yet

สถานะ 2026-11-30 / Status:

- **ซอร์สแก้แล้ว / Source fixed** — branch `fix/security-items-5-6` (commits `3c3f661`, `382f092`, `c3980c3`),
  tests `contracts/test/RewardTokenDividend.test.js`.
- **บนเชนยังไม่แก้ / On chain NOT fixed.** `TPIXTokenFactoryV2` `0x4daE7a803348933ac9279357C0eC18fc76A7518C`
  เก็บ `rewardCreator` แบบ `immutable` = `RewardTokenCreator` `0x08D448D105e41591e1eFAE3441143aB825A04938`
  และ creator ตัวนี้ฝังโค้ด RewardToken **รุ่นเก่าที่มีบั๊ก** ไว้ในตัว
  เหรียญ Reward ทุกเหรียญที่สร้างจากเว็บหรือ `create-token.js` วันนี้ยังเป็นสัญญาเก่า
  Every Reward token created today is still the old, buggy contract. **Merging the branch changes nothing on chain.**

## ล็อกบนเว็บต้องอยู่ต่อ / Keep the web lock

ThaiXTrade `TokenFactoryPolicy::LOCKED['types.reward']` มีเหตุผล 2 ข้อ:

| # | เหตุผล / Reason | สถานะ / Status |
|---|---|---|
| 1 | สูตรปันผลผิด — คนซื้อทีหลังเคลมย้อนหลัง / ย้ายกระเป๋าเคลมซ้ำจนกองหมด | แก้ในซอร์สแล้ว ต้อง deploy ตามด้านล่าง / source only |
| 2 | ค่าธรรมเนียมตอนโอน → ขายผ่าน TPIX DEX ไม่ได้ | **ยังไม่แก้** — `contracts/src/dex` ไม่มีฟังก์ชัน `*SupportingFeeOnTransferTokens` / **not fixed** |

ห้ามเอา `types.reward` ออกจาก `LOCKED` จนกว่าข้อ 1 **และ** ข้อ 2 จะหมด และเว็บสร้างเหรียญ Reward ผ่าน factory ที่ `rewardCreator` รันโค้ดใหม่แล้ว
Do not unlock until both reasons are gone **and** the web creates Reward tokens through a factory whose `rewardCreator` runs the fixed code.

## เหรียญ Reward ที่สร้างไปแล้ว / Reward tokens already created

แก้ไม่ได้ — สัญญาไม่ upgrade ได้ และ `rewardType` / `rewardRateBps` เป็น `immutable`
หา: event `TokenCreated(tokenAddress, name, symbol, tokenOwner, category)` ของ factory `0x4daE…518C` ที่ `category == 2`
(หรือ `tokenRecords(token).category == 2`) — แจ้งผู้สร้าง/ผู้ถือ และติดป้าย "สัญญาปันผลรุ่นเก่า" บนเว็บ
They cannot be patched. List them from `TokenCreated` events with `category == 2` and warn their owners/holders.

## ขั้นตอนขึ้นเชน (เจ้าของตัดสินใจ) / Going live — owner's decision

1. `node scripts/check-deployable.js` — เชนเป็น london (ห้าม PUSH0).
2. **ต้องมี factory ใหม่**: `rewardCreator` เป็น `immutable` และ creator แต่ละตัว `bindFactory` ได้ครั้งเดียว
   (`creators/CreatorAccess.sol`) → factory ใหม่ต้องมี creator ใหม่ครบทุกช่อง
   A new factory is required, with a new creator in every slot. `scripts/deploy-token-factory.js` with a fresh
   progress file deploys a full new set; it only reuses a contract whose on-chain code matches the artifact.
3. **Launchpad**: `LaunchpadFactory` `0x2669602C0FA89Ce048798C875e1e844e5856f1E2` อ่าน `tokenRecords` จาก
   `tokenRegistry` ที่เป็น `immutable` (= factory ปัจจุบัน) และรับเฉพาะหมวด ERC20V2 — เลือกทางใดทางหนึ่ง:
   - **ก. (แนะนำ)** ใช้ factory เดิมกับทุกประเภทต่อ (Launchpad ทำงานเหมือนเดิม) และใช้ factory ใหม่ **เฉพาะ Reward** —
     เว็บต้องมีที่อยู่แยกสำหรับประเภท Reward (วันนี้ `blockchain.factory_v2_address` ใช้กับ ERC-20 ทุกประเภท)
   - **ข.** ย้ายทุกประเภทไป factory ใหม่ และ deploy `LaunchpadFactory` ใหม่ที่ชี้ factory ใหม่
4. Verify ซอร์สของ `RewardTokenCreator` ตัวใหม่บน Blockscout (`scripts/verify-sources.js`) แล้วสร้างเหรียญ Reward
   ทดสอบยอดเล็ก ๆ ลองกรณีคนซื้อทีหลังและย้ายกระเป๋าบนเชนจริง — ต้องเคลมย้อนหลังไม่ได้
5. **เพดานซัพพลายบนเว็บ**: บนเชนเหรียญ Reward โหมดปันผล (type 1/2) มีซัพพลายได้ไม่เกิน `MAX_SUPPLY = 1e33` หน่วยเล็กสุด
   = `10^(33 − decimals)` เหรียญ (10^15 ที่ 18 ทศนิยม) แต่ `TokenFactoryPolicy::MAX_SUPPLY_CEILING` = 10^30 เหรียญและไม่คิดทศนิยม
   → ต้องจำกัดประเภท Reward ตามสูตรนี้ ไม่งั้นการสร้างจะ revert `RT: supply too large`
   On chain a dividend Reward token caps supply at `10^(33 − decimals)` whole tokens; the web must clamp to it.
6. แก้ข้อ 2 (DEX) ให้เสร็จ แล้วค่อยลบ `types.reward` ออกจาก `LOCKED`.
