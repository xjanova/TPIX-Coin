# Owner Timelock (48 h) — TPIX Chain 4289

ใครเป็นเจ้าของสัญญาแอดมิน / Who owns the admin contracts:
`USDT_TPIX`, `TPIXBridgeMinter`, `TPIXBridgeVault`, `NodeRegistryV2`, `ValidatorKYC`, and `TPIXDEXFactory` (`feeToSetter`) are all owned by **TPIXOwnerTimelock**.
Its address is in `contracts/deployments/timelock-4289.json`.

| Role | Who | Can do |
|---|---|---|
| proposer + executor + canceller | owner EOA `0xD2eAB07809921fcB36c7AB72D7B5D8D2C12A67d7` | schedule, execute after 48 h, cancel |
| canceller | backup wallet (`BACKUP_CANCELLER`) | cancel only |
| admin | the timelock itself | role changes also wait 48 h |
| guardian (on Minter / Vault) | owner EOA + server guardian | `pause()` **instantly**, no timelock |

ทุกคำสั่ง owner ต้องรอ 48 ชม. ถ้าเรียกตรงจาก EOA จะ revert (`OwnableUnauthorizedAccount` / `TPIX: FORBIDDEN`).
Every owner call waits 48 h. Calling it directly from the EOA reverts.

## 1. ตั้งคิวคำสั่ง / Schedule an owner action

```powershell
cd contracts
$env:DEPLOYER_KEY = "<owner EOA key>"   # never commit it
npx hardhat console --network tpix
```
```js
const tl = await ethers.getContractAt("TPIXOwnerTimelock", "<timelock>")
const target = await ethers.getContractAt("TPIXBridgeMinter", "0x5c4Bc48F2b20bCBFAbbFD35c23c023F72Ab9D90a")
const data = target.interface.encodeFunctionData("setDailyCap", [10_000n * 10n ** 6n])
const salt = ethers.id("2026-12-01 raise minter cap")   // unique text per action
const args = [await target.getAddress(), 0, data, ethers.ZeroHash, salt]
await (await tl.schedule(...args, await tl.getMinDelay())).wait()
const id = await tl.hashOperation(...args); id           // keep the id
```
ทุกคนเห็นคำสั่งที่รออยู่ได้จาก event `CallScheduled` บน explorer — นี่คือจุดประสงค์ของ timelock.
Anyone can see the pending action (`CallScheduled` event) during the 48 h.

## 2. รอแล้วสั่งรัน / Wait, then execute

```js
await tl.getOperationState(id)   // 1 = Waiting, 2 = Ready, 3 = Done
await (await tl.execute(...args)).wait()   // same args as schedule, after 48 h
```
รันก่อนครบเวลา → `TimelockUnexpectedOperationState`. Several calls at once: `scheduleBatch` / `executeBatch`.

## 3. ยกเลิก / Cancel

From the owner EOA **or** the backup wallet (set `DEPLOYER_KEY` to that key):
```js
await (await tl.cancel(id)).wait()
```
ใช้เมื่อเห็นคำสั่งที่ไม่ได้ตั้งเอง (EOA อาจหลุด) — ยกเลิกได้ทุกครั้งก่อนถูก execute.
If you see an action you did not schedule, the EOA key may be stolen: cancel it, then move the funds/roles you still can.

## 4. ฉุกเฉิน / Emergency pause (no timelock)

| Contract | Instant pause | Unpause |
|---|---|---|
| `TPIXBridgeMinter` | `pause()` by any guardian (EOA is one) — stops all USDT_TPIX minting | timelock, 48 h |
| `TPIXBridgeVault` | `pause()` by any guardian — stops lock + release | timelock, 48 h |
| `USDT_TPIX` token itself | **none** — `pause()` is owner-only → 48 h | timelock |
| `NodeRegistryV2` registration | **none** — `setRegistrationPaused` is owner-only → 48 h | timelock |

```js
const m = await ethers.getContractAt("TPIXBridgeMinter", "0x5c4Bc48F2b20bCBFAbbFD35c23c023F72Ab9D90a")
await (await m.pause()).wait()        // from a guardian key
```
On 2026-11-30 the Minter was a USDT_TPIX bridge and the EOA was not (check `BridgeSet` events for others), so pausing the Minter stops new USDT_TPIX at once. A full token freeze (transfers) still takes 48 h.
Uptime reports on NodeRegistryV2 keep working through `uptimeOracle` (not owner-only).

ระวัง: `setGuardian` เองก็ต้องผ่าน timelock — เพิ่ม guardian ล่วงหน้า อย่ารอวันเกิดเหตุ.
Adding a guardian also takes 48 h — add them before you need them.

## 5. Handover / re-check

`contracts/scripts/handover-to-timelock.js` (modes `plan` · `deploy` · `transfer` · `accept` · `finalize` · `verify`). Run `HANDOVER_MODE=verify` any time to re-check the owners, the 48 h delay, and the roles.

`transfer` ต้องตั้งเพิ่ม / extra env for `transfer`:
```powershell
$env:HANDOVER_MODE    = "transfer"
$env:CONFIRM_ONE_STEP = "ValidatorKYC"   # one-step Ownable — transferOwnership is final at once, no accept step
npx hardhat run scripts/handover-to-timelock.js --network tpix
```
- Without `CONFIRM_ONE_STEP=ValidatorKYC`, `transfer` stops before sending anything.
- `transfer` only hands over to the timelock recorded by `deploy` in `contracts/deployments/timelock-4289.json`. A `TIMELOCK` env pointing anywhere else is refused unless `TIMELOCK_OVERRIDE=1`.
- The timelock's runtime code must hash to the compiled `TPIXOwnerTimelock` (immutables masked). A look-alike with the same roles is refused, even with the override.
- If a `pendingOwner()` read fails with a network/RPC error, the run stops with "RPC/network problem". It is never taken to mean the contract is one-step.
