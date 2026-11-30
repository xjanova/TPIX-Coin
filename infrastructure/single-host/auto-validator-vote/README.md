# tpix-auto-validator-vote — โหวตเข้าอัตโนมัติ / automatic IBFT auth votes

โหนดที่ผ่านการอนุมัติบนเชน **ครบทุกข้อ** จะถูกเสนอ `ibft propose --vote auth` จาก validator ในเครื่องเชนนี้เอง
ไม่ต้องให้เจ้าของเชน SSH มาโหวตทีละตัว (ขั้น 7 ของ [runbook](../../../docs/VALIDATOR-ONBOARDING-RUNBOOK.md))

A node that passes every on-chain approval gets an `ibft propose --vote auth` from each validator running on
this host. It never votes `drop`.

## เกณฑ์ (ต้องตรงกับแอปเดสก์ท็อป TPIX-Masternode) / Eligibility

1. NodeRegistryV2 `0x0611E374…4098` — โหนดของกระเป๋าที่ stake: status **Active (1)** และ tier **Validator (3)**
2. ValidatorKYC `0x55E918D8…94a3` — `isApproved(stakingWallet) == true`
3. การผูกกุญแจจาก `GET https://tpix.online/api/v1/validators/key-bindings` —
   ลายเซ็นกู้คืนได้กระเป๋าที่ stake และข้อความ (รูปแบบ `TPIX Chain validator key binding`, chain_id 4289)
   มีกระเป๋านี้ + `validator_address` + `bls_public_key` ตัวเดียวกัน — ตรวจเองในเครื่อง ไม่เชื่อเว็บ
4. `validator_address` ยังไม่อยู่ในชุด IBFT (`ibft snapshot`)

ด่านเพิ่ม / extra guards: ผ่านเกณฑ์ **> 3 ตัวพร้อมกัน = ไม่เสนอเลย + ALERT** · เสนอได้ 1 ครั้ง/ผู้สมัคร/ชั่วโมง ·
ข้ามถ้าอยู่ใน `ibft candidates` แล้ว · BLS ซ้ำกับตัวในชุด = ข้าม · node ID ต้องเป็นเพียร์กับ validator หรือ
`tpix-bootnode` ในเครื่องนี้ · ข้ามรอบเมื่อเชนไม่เดิน / มีงานถือ `/run/tpix-chain-maint.lock` / อ่านอะไรไม่ได้

ใช้ validator ที่ **รันอยู่ในเครื่องนี้** เท่านั้น (1–4 ตัว, ชื่อ `tpix-validator-N`) —
validator ที่ย้ายไปเครื่อง Windows มีตัวโหวตของแอปเดสก์ท็อปเอง เสียงรวมกันครบ `floor(N/2)+1`

## ติดตั้ง / Install (บนเครื่องเชน — ซ้อมก่อนเสมอ / dry-run first)

```bash
cd ~/TPIX-Coin && git pull
sudo docker build -t tpix-auto-validator-vote:local infrastructure/single-host/auto-validator-vote

# 1) ซ้อมหนึ่งรอบ (ไม่ส่งอะไร) — ดูว่าตัดสินอะไร
sudo mkdir -p /var/lib/tpix-auto-validator-vote
sudo docker run --rm --network host -v /var/run/docker.sock:/var/run/docker.sock \
  -v /var/lib/tpix-auto-validator-vote:/state -v /run:/hostrun:ro \
  tpix-auto-validator-vote:local --once --dry-run

# 2) ติดตั้งเป็น service — ยังเป็นโหมดซ้อม (TPIX_AUTOVOTE_DRY_RUN=1)
sudo install -m 0600 infrastructure/single-host/auto-validator-vote/tpix-auto-validator-vote.env.example /etc/tpix-auto-validator-vote.env
sudo install -m 0644 infrastructure/single-host/auto-validator-vote/tpix-auto-validator-vote.service /etc/systemd/system/
sudo systemctl daemon-reload && sudo systemctl enable --now tpix-auto-validator-vote
journalctl -u tpix-auto-validator-vote -f            # ทุกการตัดสิน (JSON หนึ่งบรรทัด)
journalctl -u tpix-auto-validator-vote -p alert      # เฉพาะ ALERT

# 3) เปิดโหวตจริง — หลังดู log ซ้อมแล้วอย่างน้อยหนึ่งวัน
sudo sed -i 's/^TPIX_AUTOVOTE_DRY_RUN=1/TPIX_AUTOVOTE_DRY_RUN=0/' /etc/tpix-auto-validator-vote.env
sudo systemctl restart tpix-auto-validator-vote
```

อัปเดตโค้ด: `git pull` → `docker build …` (คำสั่งเดิม) → `sudo systemctl restart tpix-auto-validator-vote`

## ปิด / Disable

| ต้องการ | คำสั่ง |
|---|---|
| หยุดชั่วคราว (service ยังรัน แต่ข้ามทุกรอบ) | `sudo touch /var/lib/tpix-auto-validator-vote/PAUSE` · เปิดต่อ: `sudo rm …/PAUSE` |
| กลับเป็นโหมดซ้อม | ตั้ง `TPIX_AUTOVOTE_DRY_RUN=1` แล้ว `systemctl restart` |
| ปิดถาวร | `sudo systemctl disable --now tpix-auto-validator-vote` |

ปิดตัวนี้ไม่ยกเลิกเสียงที่เสนอไปแล้ว — ดู `sudo bash infrastructure/single-host/validator-vote.sh status`
(candidates ค้างของแต่ละตัว) ถ้าต้องการถอนเสียงให้ใช้ `ibft propose … --vote drop` ด้วยมือตาม runbook ข้อ 5

## ความปลอดภัย / Security notes

- คอนเทนเนอร์เห็น `docker.sock` = สิทธิ์เท่า root บนเครื่องเชน — image มีแค่ Node + docker CLI + ethers (ล็อกเวอร์ชันใน package-lock)
- ไม่มีกุญแจ ไม่มี secret — เสียงโหวตส่งผ่าน gRPC ในคอนเทนเนอร์ validator (127.0.0.1:10000) ซึ่งไม่ออกเน็ต
- เว็บถูกเจาะ/โกหก ทำได้แค่ "ซ่อน" การผูก หรือส่งการผูกรุ่นเก่าที่กระเป๋านั้นเคยเซ็นจริง —
  สร้างการผูกปลอมไม่ได้เพราะลายเซ็นกระเป๋าตรวจในเครื่อง และ stake/KYC/ชุด IBFT อ่านจากเชนตรง
- ถอดออกยังเป็นงานมือ (runbook ข้อ 5) — โค้ดนี้ส่งได้แค่ `--vote auth`

## เทสต์ / Tests

```bash
cd infrastructure/single-host/auto-validator-vote && npm ci && npm test
```

`test/lib.test.js` เกณฑ์ + ตัวจำกัดอัตรา (ลายเซ็นจริงด้วย ethers) · `test/watcher.test.js` หนึ่งรอบทั้งเส้นทางด้วย docker/เชน/เว็บปลอม
